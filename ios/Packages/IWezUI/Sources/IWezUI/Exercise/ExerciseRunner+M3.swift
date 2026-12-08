import Foundation
import IWezModel

/// The M3 exercise's steps (`M3ExerciseStep`, DESIGN §10.6, §7.10, E6, U11): resize to phone as
/// the user takes it, through the objects the pane menu, its confirmation, the header chip and
/// paging reach: `ActionController.phoneSizeItem(for:)` (the menu item), `requestResizeToPhone`
/// with the cells the pane gets alone in the content area (`ExerciseScreen.phoneFitSize`), the
/// alert's Cancel and Resize buttons (`cancelResize`, `confirm`), the chip's restore
/// (`restorePaneSize`, offered while `PhoneSizeChipLabel` says so), and a page to the tab's other
/// pane, which the screen reports to `leftPane(_:now:)`. Outcomes are read from the stores: the
/// action's reply, the model's pane (size, zoom) and the pane's `PhoneSizeStore` record. Each
/// confirmed resize holds the phone size for `M3ExercisePlan.phoneSizeHold` before the step goes
/// on, so the session scripts' mux samples see both resizes. A step that fails while the pane
/// still has a record restores it before the next step (`cleanup_restore=`), so a failed run does
/// not leave the pane zoomed at the phone size on the mux.
/// Pause states: `resize-ask` (the confirmation on screen), `phone-sized` (the pane at the phone
/// size, with the chip) and `restored`.
extension ExerciseRunner {
    /// A confirmed resize to phone, as the model and the phone-size store show it afterwards.
    private struct PhoneResize {
        var tab: UInt64
        /// The pane's desktop size before the resize.
        var before: TerminalSize
        /// The size the resize sent.
        var phone: TerminalSize
        /// `ok`, `failed`, `no-reply` or `not-sent`.
        var result: String
        var zoomed: Bool
        var size: TerminalSize?
        /// The header chip is up for the pane and offers the restore.
        var chip: Bool

        var ok: Bool { result == "ok" && zoomed && size == phone && chip }
    }

    /// A resize that was confirmed, or the step's result when nothing could be asked.
    private enum ResizeOutcome {
        case resized(PhoneResize)
        case notAsked(StepResult)
    }

    /// A restore of the desktop size, as the model and the phone-size store show it afterwards.
    private struct PhoneRestore {
        /// `ok`, `failed`, `no-reply` or `not-sent`.
        var result: String
        /// The pane is back at its size from before, and the store reported no mismatch.
        var exact: Bool
        var size: TerminalSize?
        /// A pane of the tab is still zoomed.
        var zoomed: Bool
        /// The pane still has a phone-size record.
        var record: Bool

        var ok: Bool { result == "ok" && exact && !zoomed && !record }
    }

    /// Runs the M3 steps from the launch pane on `screen`: logs the start line, writes the expected
    /// PDU list, then each step.
    func runM3(on screen: any ExerciseScreen, pane: PaneRef, alias: String) async throws {
        guard let otherID = exercisePanes[M3ExercisePlan.otherRole] else { throw Stop.refused(reason: "no-other-pane") }
        let other = PaneRef(host: pane.host, pane: otherID)
        log("exercise start name=\(M3ExercisePlan.name) host=\(alias) pane=\(pane.pane) other=\(otherID)")
        try writeExpected(M3ExercisePlan.expectedPDUs(), host: alias, pane: pane)
        guard let actions else { throw Stop.failed(reason: "no-action-controller") }
        for step in M3ExerciseStep.allCases {
            try await runStep(step.rawValue) {
                let result = switch step {
                case .offer: try await m3Offer(pane, other: other, actions: actions)
                case .resizeCancel: try await m3ResizeCancel(pane, screen: screen, actions: actions)
                case .resizeConfirm: try await m3ResizeConfirm(pane, screen: screen, actions: actions)
                case .restoreLeave: try await m3RestoreLeave(pane, other: other, screen: screen, actions: actions)
                case .restoreChip: try await m3RestoreChip(pane, screen: screen, actions: actions)
                }
                return try await restoringAfterFailure(result, pane: pane, actions: actions)
            }
            switch step {
            case .resizeConfirm: try await pause("phone-sized")
            case .restoreChip: try await pause("restored")
            case .offer, .resizeCancel, .restoreLeave: break
            }
        }
    }

    // MARK: Steps

    /// The pane menu's item for the launch pane (offered) and for the tab's other pane (refused:
    /// only the active pane is offered).
    private func m3Offer(_ pane: PaneRef, other: PaneRef, actions: ActionController) async throws -> StepResult {
        guard let location = try await location(of: pane) else {
            return StepResult(ok: false, details: "reason=pane-not-in-model")
        }
        let active = actions.phoneSizeItem(for: pane)
        let otherItem = actions.phoneSizeItem(for: other)
        let otherInTab = location.tab.panes.contains { $0.ref == other }
        var refused = false
        if case .resize(refusal: _?) = otherItem { refused = true }
        let details = "active=\(Self.offerToken(active)) other=\(Self.offerToken(otherItem))"
            + " other_reason=\(Self.refusalToken(otherItem))"
        return StepResult(
            ok: active == .resize(refusal: nil) && refused && otherInTab,
            details: details + (otherInTab ? "" : " reason=other-not-in-tab"))
    }

    /// Asks, holds the confirmation for the screenshot, then its Cancel: nothing goes out.
    /// `cancelled=yes` when the question asked was still up after the pause and its Cancel closed it.
    private func m3ResizeCancel(_ pane: PaneRef, screen: any ExerciseScreen, actions: ActionController) async throws -> StepResult {
        guard let fit = try await phoneFit(of: pane, on: screen) else {
            return StepResult(ok: false, details: "asked=no reason=no-phone-fit")
        }
        let before = Set(stores.actions.records.map(\.id))
        actions.requestResizeToPhone(pane, fitting: fit)
        guard let asked = actions.pendingResize, asked.pane == pane else {
            return StepResult(ok: false, details: "asked=no reason=not-asked")
        }
        try await pause("resize-ask")
        let held = actions.pendingResize?.id == asked.id
        // The confirmation's Cancel button, which answers only the question on screen.
        if held { actions.cancelResize() }
        let cancelled = held && actions.pendingResize == nil
        // Lets the alert finish closing before the next question.
        try await settle()
        let sent = stores.actions.records.filter { $0.host == pane.host && !before.contains($0.id) }.count
        let record = stores.phoneSizes.record(for: pane) != nil
        let reason = !held ? " reason=question-gone" : record ? " reason=record" : ""
        return StepResult(
            ok: cancelled && sent == 0 && !record,
            details: "asked=yes cancelled=\(Self.yesNo(cancelled)) sent=\(sent)" + reason)
    }

    private func m3ResizeConfirm(_ pane: PaneRef, screen: any ExerciseScreen, actions: ActionController) async throws -> StepResult {
        let resize: PhoneResize
        switch try await resizeToPhone(pane, screen: screen, actions: actions) {
        case let .resized(done): resize = done
        case let .notAsked(result): return result
        }
        return StepResult(
            ok: resize.ok,
            details: "tab=\(resize.tab) before=\(Self.sizeToken(resize.before)) phone=\(Self.sizeToken(resize.phone))"
                + " result=\(resize.result) zoomed=\(Self.yesNo(resize.zoomed)) size=\(Self.sizeToken(resize.size))"
                + " chip=\(Self.yesNo(resize.chip))")
    }

    /// Pages to the tab's other pane, which restores the launch pane (§10.6), then back.
    private func m3RestoreLeave(
        _ pane: PaneRef, other: PaneRef, screen: any ExerciseScreen, actions: ActionController
    ) async throws -> StepResult {
        let desktop = stores.phoneSizes.record(for: pane)?.sizeBefore
        let failureBefore = stores.actions.latestFailure?.id
        let before = Set(stores.actions.records.map(\.id))
        try ensureAllowed()
        screen.go(to: other)
        let left = screen.pane == other
        let restore = try await awaitRestore(of: pane, sentAfter: before, desktop: desktop, failureBefore: failureBefore)
        try ensureAllowed()
        screen.go(to: pane)
        let back = try await waitUntil(timing.stateTimeout) { screen.pane == pane && screen.hasFrame }
        let reason = !left ? " reason=not-left" : !back ? " reason=not-back" : ""
        return StepResult(
            ok: left && back && restore.ok, details: "left=\(left ? "page" : "none") " + Self.details(restore) + reason)
    }

    /// Resizes again, then restores through the header chip.
    private func m3RestoreChip(_ pane: PaneRef, screen: any ExerciseScreen, actions: ActionController) async throws -> StepResult {
        let resize: PhoneResize
        switch try await resizeToPhone(pane, screen: screen, actions: actions) {
        case let .resized(done): resize = done
        case let .notAsked(result): return result
        }
        guard resize.ok else {
            return StepResult(
                ok: false,
                details: "resized=no phone=\(Self.sizeToken(resize.phone)) result=\(resize.result)"
                    + " zoomed=\(Self.yesNo(resize.zoomed)) size=\(Self.sizeToken(resize.size)) chip=\(Self.yesNo(resize.chip))")
        }
        // The size the store took at the confirm, and compares the restore with.
        let desktop = stores.phoneSizes.record(for: pane)?.sizeBefore
        let failureBefore = stores.actions.latestFailure?.id
        let before = Set(stores.actions.records.map(\.id))
        try ensureAllowed()
        // The chip's tap (`TerminalScreen.phoneSizeChip(for:)`), offered as `resize.chip` checked.
        actions.restorePaneSize(pane)
        let restore = try await awaitRestore(of: pane, sentAfter: before, desktop: desktop, failureBefore: failureBefore)
        return StepResult(
            ok: restore.ok, details: "resized=yes phone=\(Self.sizeToken(resize.phone)) " + Self.details(restore))
    }

    // MARK: Resize and restore

    /// A failed step never leaves the pane at the phone size: while the pane still has a
    /// phone-size record (its resize went out and was not restored), the step restores it the way
    /// the chip does and waits for the outcome, logged as `cleanup_restore=ok|failed|not-sent|pending`.
    /// A restore already out (the record is restoring) is not sent again: the step waits for the
    /// store to settle it, `pending` when it has not within the store's own reply and check timeouts.
    private func restoringAfterFailure(
        _ result: StepResult, pane: PaneRef, actions: ActionController
    ) async throws -> StepResult {
        guard !result.ok, let record = stores.phoneSizes.record(for: pane) else { return result }
        let failureBefore = stores.actions.latestFailure?.id
        let cleanup: String
        if record.state == .restoring {
            let settled = try await waitUntil(stores.phoneSizes.replyTimeout + stores.phoneSizes.restoreCheckTimeout) {
                self.stores.phoneSizes.record(for: pane)?.state != .restoring
            }
            // The store drops the record once a model shows the pane unzoomed (reporting a size
            // other than the one before), or when it stops waiting; a failed restore puts the
            // record back in the state it left, which leaves the pane zoomed: `failed`.
            let restore = restoreOutcome(of: pane, result: "ok", desktop: record.sizeBefore, failureBefore: failureBefore)
            cleanup = !settled ? "pending" : restore.ok ? "ok" : "failed"
        } else {
            let before = Set(stores.actions.records.map(\.id))
            try ensureAllowed()
            actions.restorePaneSize(pane)
            // A restore asked for while the resize's reply is awaited goes out when the reply comes,
            // or when the store stops waiting for it.
            let sendTimeout = record.state == .resizing
                ? stores.phoneSizes.replyTimeout + timing.stateTimeout : timing.stateTimeout
            let restore = try await awaitRestore(
                of: pane, sentAfter: before, desktop: record.sizeBefore, failureBefore: failureBefore,
                sendTimeout: sendTimeout)
            cleanup = restore.ok ? "ok" : restore.result == "not-sent" ? "not-sent" : "failed"
        }
        return StepResult(ok: false, details: result.details + " cleanup_restore=\(cleanup)")
    }

    /// Asks to resize `pane` to what its view shows, confirms, and waits for the reply and for a
    /// model that shows the pane zoomed at the phone size with its record settled, then holds that
    /// size for `M3ExercisePlan.phoneSizeHold`; a failure result when nothing could be asked.
    private func resizeToPhone(
        _ pane: PaneRef, screen: any ExerciseScreen, actions: ActionController
    ) async throws -> ResizeOutcome {
        guard let location = try await location(of: pane) else {
            return .notAsked(StepResult(ok: false, details: "reason=pane-not-in-model"))
        }
        guard let fit = try await phoneFit(of: pane, on: screen) else {
            return .notAsked(StepResult(ok: false, details: "reason=no-phone-fit"))
        }
        actions.requestResizeToPhone(pane, fitting: fit)
        guard let request = actions.pendingResize, request.pane == pane,
              case let .resizeToPhone(_, _, cols, rows) = request.action
        else {
            return .notAsked(StepResult(ok: false, details: "reason=not-asked"))
        }
        let phone = TerminalSize(cols: cols, rows: rows)
        // The question on screen, as the user reads it before the Resize button.
        try await settle()
        let results = try await send { actions.confirm(request) }
        let result = Self.resultToken(results)
        // The mux's resize may show only in its next pane list after the reply.
        let phoneSized = try await waitUntil(timing.actionTimeout) {
            let shown = self.stores.model.location(of: pane)?.pane
            return shown?.isZoomed == true && shown.map { TerminalSize(cols: $0.cols, rows: $0.rows) } == phone
                && self.stores.phoneSizes.record(for: pane)?.state == .phoneSized
        }
        if phoneSized { try await Task.sleep(for: M3ExercisePlan.phoneSizeHold) }
        let shown = stores.model.location(of: pane)?.pane
        let record = stores.phoneSizes.record(for: pane)
        let chip = record.map { $0.state == .phoneSized && PhoneSizeChipLabel($0).offersRestore } ?? false
        return .resized(PhoneResize(
            tab: location.tab.tabID, before: TerminalSize(cols: location.pane.cols, rows: location.pane.rows),
            phone: phone, result: result, zoomed: shown?.isZoomed ?? false,
            size: shown.map { TerminalSize(cols: $0.cols, rows: $0.rows) }, chip: chip))
    }

    /// Waits for the restore of `pane` the app sent after `before` (by the chip, or by the screen
    /// on leaving the pane) to go out within `sendTimeout` (nil: `timing.stateTimeout`), its reply,
    /// and the phone-size store's check of the model after it. `desktop` is the size the pane had
    /// before its resize; `failureBefore` the failure the store had shown before the restore.
    private func awaitRestore(
        of pane: PaneRef, sentAfter before: Set<ActionsStore.Key>, desktop: TerminalSize?, failureBefore: UUID?,
        sendTimeout: Duration? = nil
    ) async throws -> PhoneRestore {
        var sent: ActionsStore.Record?
        _ = try await waitUntil(sendTimeout ?? timing.stateTimeout) {
            sent = self.stores.actions.records.first { record in
                guard record.host == pane.host, !before.contains(record.id),
                      case let .restorePaneSize(_, restored) = record.action
                else { return false }
                return restored == pane.pane
            }
            return sent != nil
        }
        var result = "not-sent"
        if let sent {
            let reply = await stores.actions.awaitResult(host: pane.host, id: sent.id.actionID, timeout: timing.actionTimeout)
            result = Self.resultToken([reply])
            // The store drops the record once a model shows the pane unzoomed, or reports that none
            // came within its check timeout.
            _ = try await waitUntil(timing.actionTimeout) { self.stores.phoneSizes.record(for: pane) == nil }
        }
        return restoreOutcome(of: pane, result: result, desktop: desktop, failureBefore: failureBefore)
    }

    /// The restore of `pane` as the model and the phone-size store show it now, with `result` as
    /// its reply's token.
    private func restoreOutcome(of pane: PaneRef, result: String, desktop: TerminalSize?, failureBefore: UUID?) -> PhoneRestore {
        let location = stores.model.location(of: pane)
        let size = location.map { TerminalSize(cols: $0.pane.cols, rows: $0.pane.rows) }
        let zoomed = location?.tab.panes.contains(where: \.isZoomed) ?? false
        let record = stores.phoneSizes.record(for: pane) != nil
        let reported = stores.actions.latestFailure?.id != failureBefore
        let exact = desktop != nil && size == desktop && !zoomed && !record && !reported
        return PhoneRestore(result: result, exact: exact, size: size, zoomed: zoomed, record: record)
    }

    /// What the pane menu's Resize to phone reads once `pane` is on `screen` and laid out.
    private func phoneFit(of pane: PaneRef, on screen: any ExerciseScreen) async throws -> TerminalSize? {
        var fit: TerminalSize?
        _ = try await waitUntil(timing.stateTimeout) {
            fit = screen.pane == pane ? screen.phoneFitSize : nil
            return fit != nil
        }
        return fit
    }

    // MARK: Tokens

    /// `ok`, `failed`, `no-reply` (sent, no reply in time) or `not-sent`, for one action's replies.
    private static func resultToken(_ results: [ActionResult?]) -> String {
        guard results.count == 1 else { return results.isEmpty ? "not-sent" : "sent-\(results.count)" }
        guard let result = results[0] else { return "no-reply" }
        return result.ok ? "ok" : "failed"
    }

    /// `enabled`, `disabled` (refused), `restore` (a record's restore) or `none` (not in the model).
    private static func offerToken(_ item: ActionController.PhoneSizeItem?) -> String {
        switch item {
        case .resize(refusal: nil): "enabled"
        case .resize: "disabled"
        case .restore: "restore"
        case nil: "none"
        }
    }

    /// The refusal of a refused item, `-` otherwise.
    private static func refusalToken(_ item: ActionController.PhoneSizeItem?) -> String {
        guard case let .resize(refusal?) = item else { return "-" }
        return switch refusal {
        case .notActivePane: "not-active-pane"
        case .tabIsZoomed: "tab-is-zoomed"
        }
    }

    /// `restore=… exact=… size=… zoomed=… record=…`.
    private static func details(_ restore: PhoneRestore) -> String {
        "restore=\(restore.result) exact=\(yesNo(restore.exact)) size=\(sizeToken(restore.size))"
            + " zoomed=\(yesNo(restore.zoomed)) record=\(yesNo(restore.record))"
    }

    /// `<cols>x<rows>`, `-` when unknown.
    static func sizeToken(_ size: TerminalSize?) -> String {
        size.map { "\($0.cols)x\($0.rows)" } ?? "-"
    }
}
