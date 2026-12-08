#if canImport(UIKit)
import CryptoKit
import IWezInput
import IWezModel
import IWezRender
import UIKit
import UniformTypeIdentifiers

/// The M2 exercise's workspace steps (DESIGN §10.5, §7.7): image paste into a throwaway host, the
/// workspace overview, iPad splits and the per-pane input lock across two windows. Each goes
/// through what the user's action reaches: the key-input view's Paste, the bottom bar's
/// long-press handler and the overview's cards, a split's tap handler, `WorkspaceWindows.open`
/// and the docked accessory bar of each window.
extension ExerciseRunner {
    // MARK: Image paste

    /// A small PNG on the pasteboard and the key-input view's Paste (Cmd+V, the edit menu): with
    /// no text on the pasteboard the image uploads into the host's upload directory over its SSH
    /// connection and the uploaded file's path goes into the key-echo pane as one paste (§10.5).
    /// The host's directory must be a throwaway one (`-iwez.seedUploadDir`); the session scripts
    /// check the file's `sha256=` on the host and delete it.
    func imagePaste(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        let id = "pane=\(pane.pane)"
        guard let directory = record(pane.host)?.uploadDirectory, LaunchOptions.throwawayDirectory(directory) != nil else {
            return StepResult(ok: false, details: "\(id) reason=upload-directory-not-throwaway")
        }
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        guard let png = Self.exercisePNG() else { return StepResult(ok: false, details: "\(id) reason=no-png") }
        let sha256 = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let upload = screen.commands.imagePaste
        let previous = upload.lastUploadedPath
        upload.problem = nil
        UIPasteboard.general.setData(png, forPasteboardType: UTType.png.identifier)
        let imageOnly = UIPasteboard.general.hasImages && !UIPasteboard.general.hasStrings
        try ensureAllowed()
        // Paste on the key-input view: an image and no text goes to image paste.
        screen.keyboard.keyInput.paste(nil)
        _ = try await waitUntil(timing.actionTimeout + timing.actionTimeout + timing.actionTimeout) {
            upload.lastUploadedPath != previous || upload.problem != nil
        }
        let path = upload.lastUploadedPath != previous ? upload.lastUploadedPath : nil
        let problem = upload.problem.map { " problem=" + Self.token($0.title) } ?? ""
        var reached = false
        if let path {
            let typed = Array(("\u{1B}[200~" + ImagePasteText.typedPath(path) + "\u{1B}[201~").utf8)
            let feed = screen.session.feed(for: pane)
            reached = try await waitUntil(timing.stateTimeout) {
                Self.endsWithTail(M2ExercisePlan.echoedBytes(in: Self.visibleLines(feed)), of: typed)
            }
        }
        upload.problem = nil
        UIPasteboard.general.string = Self.pasteboardSentinel
        let inDirectory = path.map { LaunchOptions.throwawayDirectory($0) != nil && $0.hasSuffix(".png") } ?? false
        return StepResult(
            ok: imageOnly && path != nil && inDirectory && reached,
            details: "\(id) directory=\(Self.token(directory)) image_only=\(Self.yesNo(imageOnly))"
                + " upload=\(path == nil ? "failed" : "ok") path=\(Self.token(path)) bytes=\(png.count) sha256=\(sha256)"
                + " in_directory=\(Self.yesNo(inDirectory)) reached=\(Self.yesNo(reached))" + problem)
    }

    /// An 8×8 opaque PNG: small, and the same bytes every run.
    private static func exercisePNG() -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 8, height: 8)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor(red: 0.1, green: 0.6, blue: 0.7, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Whether `echoed` ends with the end of `sent`: all of it, or as much as the pane still
    /// shows when `sent` is longer than the rows on screen.
    static func endsWithTail(_ echoed: [UInt8], of sent: [UInt8]) -> Bool {
        let count = min(echoed.count, sent.count)
        return count > 0 && echoed.suffix(count).elementsEqual(sent.suffix(count))
    }

    // MARK: Overview

    /// The bottom bar's long-press handler opens the workspace overview (§10.5, §7.3): every pane of
    /// the launch pane's workspace shows as a block-mode Metal mini-render fed by that pane's rows,
    /// and the host subscribes each one (the overview's viewer: 2 Hz thumbnails; the pane on the
    /// screen stays at 10 Hz). The overview's grid is lazy: a card makes its mini-renders once it
    /// scrolls into view (on an iPhone the cards stack in one column taller than the screen). So
    /// the step scrolls the grid through its whole height as a user would (`scrolled=<offsets>`,
    /// 0 when every card was on screen) and counts each pane's mini-render once it has been on
    /// screen with rows; then it scrolls back to the top. A tap on another pane's card shows that
    /// pane on the screen, locally, and closes the overview; nothing is sent (§7.7).
    func overview(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        guard let workspace = stores.model.location(of: pane)?.workspace else {
            return StepResult(ok: false, details: "pane=\(pane.pane) reason=no-workspace")
        }
        let panes = workspace.panes.map(\.ref)
        // TerminalBottomBar's long-press.
        screen.showOverview()
        let opened = try await waitUntil(timing.stateTimeout) { screen.overviewIsShown }
        var seen = Set<ObjectIdentifier>()
        var drawn = Set<PaneRef>()
        func collect() -> Bool {
            let surfaces = Self.blockSurfaces()
            seen.formUnion(surfaces.map(ObjectIdentifier.init))
            for ref in panes where !drawn.contains(ref) {
                let store = screen.overview.feed(for: ref).store
                if store.hasFrame, surfaces.contains(where: { $0.renderer.store == store }) { drawn.insert(ref) }
            }
            return drawn.count == panes.count
        }
        _ = try await waitUntil(timing.stateTimeout + timing.stateTimeout, collect)
        var scrolled = 0
        if drawn.count < panes.count, let scroll = Self.overviewScrollView() {
            let offsets = M2ExercisePlan.scrollOffsets(
                contentHeight: scroll.contentSize.height, viewportHeight: scroll.bounds.height,
                insetTop: scroll.adjustedContentInset.top, insetBottom: scroll.adjustedContentInset.bottom)
            for offset in offsets where drawn.count < panes.count {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: offset), animated: false)
                scrolled += 1
                _ = try await waitUntil(timing.settle, collect)
            }
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: offsets[0]), animated: false)
        }
        let thumbnails = seen.count
        let matched = drawn.count
        let shown = Set(screen.session.shownPanes.map(\.pane))
        let others = panes.filter { !shown.contains($0.pane) }
        var subscriptions: [UInt64: SubscriptionParams] = [:]
        let deadline = ContinuousClock.now + timing.stateTimeout
        repeat {
            subscriptions = await hostActor(pane.host)?.subscribedPanes() ?? [:]
            if panes.allSatisfy({ subscriptions[$0.pane] != nil }) { break }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        let subscribedAll = panes.allSatisfy { subscriptions[$0.pane] != nil }
        let thumbnailRate = !others.isEmpty && others.allSatisfy { subscriptions[$0.pane] == .thumbnail }
            && shown.allSatisfy { subscriptions[$0] == .viewed }
        try await pause("overview")
        var cardOpened = false
        let other = others.first
        if let other {
            // A tap on that pane's card: the overview opens it and closes.
            screen.overview.open(other)
            screen.closeOverview()
            cardOpened = try await waitUntil(timing.stateTimeout) { screen.pane == other && !screen.overviewIsShown }
        }
        if screen.overviewIsShown { screen.closeOverview() }
        try await settle()
        _ = try await show(pane, on: screen)
        return StepResult(
            ok: opened && matched == panes.count && thumbnails >= panes.count && subscribedAll && thumbnailRate && cardOpened,
            details: "pane=\(pane.pane) opened=\(Self.yesNo(opened)) panes=\(panes.count) thumbnails=\(thumbnails)"
                + " matched=\(matched) scrolled=\(scrolled) blocks=\(Self.yesNo(thumbnails > 0))"
                + " subscribed_all=\(Self.yesNo(subscribedAll))"
                + " thumbnail_rate=\(Self.yesNo(thumbnailRate)) opened_pane=\(other.map { String($0.pane) } ?? "-")"
                + " card_opened=\(Self.yesNo(cardOpened))")
    }

    /// The scroll view of the overview's grid: the nearest scroll view around a mini-render.
    private static func overviewScrollView() -> UIScrollView? {
        for surface in blockSurfaces() {
            var view = surface.superview
            while let current = view {
                if let scroll = current as? UIScrollView { return scroll }
                view = current.superview
            }
        }
        return nil
    }

    /// The block-mode mini-renders on display in any of the app's windows.
    private static func blockSurfaces() -> [TerminalSurfaceView] {
        windows().flatMap { views(of: TerminalSurfaceView.self, in: $0) }
            .filter { $0.renderer.detail == .blocks && $0.window != nil }
    }

    private static func windows() -> [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }

    /// Every view of type `V` in `view`'s hierarchy.
    static func views<V: UIView>(of type: V.Type, in view: UIView) -> [V] {
        view.subviews.flatMap { subview in ((subview as? V).map { [$0] } ?? []) + views(of: type, in: subview) }
    }

    // MARK: Splits

    /// iPad in a regular-width window (§7.7): the `split` fixture's three-pane tab shows as three
    /// real splits, at 7 pt or larger (`font_pt=`, the smallest of the three views' font sizes),
    /// and the app hides the sidebar for them itself (`sidebar=auto`), in portrait and landscape
    /// alike. The step starts from a sidebar on screen: one hidden before the step
    /// (`sidebar_before=hidden`, the split view's own state in portrait) is shown first, as the
    /// sidebar button would, and the step waits until the split view shows it and has finished
    /// moving (a user cannot tap the next thing mid-animation either); `sidebar_ui_before=` must
    /// then read `shown`. Then the screen pages to the split tab and the app must hide the sidebar,
    /// in its state (`.detailOnly`) and on screen (`sidebar_ui=hidden`: the split view's display
    /// mode; `none` where no split view is found and `moving` mid-animation fail too). At the end
    /// the sidebar goes back to how the step found it. When the splits do not show, the step hides
    /// the sidebar itself, only to see the rest of the step; that run fails (`sidebar=forced`), as
    /// does a sidebar left showing (`sidebar=shown`) or one that could not be shown first
    /// (`sidebar=hidden`). With input armed (the docked accessory bar), a tap on another split's
    /// content moves focus to it locally and input re-arms for it; the splits stay. Compact layouts
    /// skip the step (`skipped=yes reason=compact`). Nothing is sent: focus is never
    /// `SetFocusedPane` (§7.10).
    func splits(screen: TerminalExerciseScreen, launch: PaneRef) async throws -> StepResult {
        guard let launchView = try await show(launch, on: screen) else { return Self.notShown(launch) }
        guard Self.deviceClass(of: launchView) == .pad, router.layout == .split else {
            return StepResult(ok: true, details: "pane=\(launch.pane) skipped=yes reason=compact")
        }
        guard let splitID = exercisePanes[M2ExercisePlan.splitRole] else {
            return StepResult(ok: false, details: "pane=\(launch.pane) reason=no-split-pane")
        }
        let rootWindow = launchView.window
        // A sidebar hidden already would pass for one the splits hid.
        let sidebarBefore = router.columnVisibility
        if sidebarBefore == .detailOnly { router.columnVisibility = .all }
        let sidebarAtStart = try await settledSidebar(in: rootWindow)
        let visibleAtStart = router.columnVisibility != .detailOnly && sidebarAtStart == .shown
        let first = PaneRef(host: launch.host, pane: splitID)
        guard try await show(first, on: screen) != nil else { return Self.notShown(first) }
        var shown = try await waitUntil(timing.stateTimeout + timing.stateTimeout) {
            screen.session.splitPanes.count == 3 && router.columnVisibility == .detailOnly
        }
        let sidebarOnScreen = try await settledSidebar(in: rootWindow)
        // Before the step hides it: hidden by the app alone, in its state and on screen.
        let autoHidden = shown && visibleAtStart && router.columnVisibility == .detailOnly && sidebarOnScreen == .hidden
        var forced = false
        if !shown, router.columnVisibility != .detailOnly {
            router.columnVisibility = .detailOnly
            forced = true
        }
        if !shown {
            shown = try await waitUntil(timing.stateTimeout + timing.stateTimeout) { screen.session.splitPanes.count == 3 }
        }
        let sidebar = autoHidden ? "auto" : forced ? "forced" : router.columnVisibility == .detailOnly ? "hidden" : "shown"
        let splitPanes = screen.session.splitPanes
        let window = screen.commands.paneView.view?.window
        let views = window.map { Self.views(of: TerminalPaneUIView.self, in: $0) }?
            .filter { splitPanes.contains($0.feed.ref) && $0.window != nil } ?? []
        let fontSize = views.map(\.renderer.fontSize).min()
        let legible = fontSize.map { $0 >= TerminalZoom.padMinimumFitWidth } ?? false
        let docked = try await dockBar(screen, pane: first)
        try await pause("splits")
        var focus = [screen.pane]
        var rearmed = docked && shown
        for target in splitPanes.filter({ $0 != first }) + [first] where rearmed {
            guard let view = views.first(where: { $0.feed.ref == target }) else {
                rearmed = false
                break
            }
            try ensureAllowed()
            view.handleSingleTap(ExerciseTap(on: view, at: CGPoint(x: view.bounds.midX, y: view.bounds.midY)))
            let moved = try await waitUntil(timing.stateTimeout) {
                screen.pane == target && screen.input.armedPane == target
            }
            focus.append(screen.pane)
            rearmed = moved
        }
        let kept = screen.session.splitPanes == splitPanes
        screen.input.setAccessoryBarRequested(false)
        let disarmed = try await waitUntil(timing.stateTimeout) { screen.input.armedPane == nil }
        _ = try await show(launch, on: screen)
        if sidebarBefore == .detailOnly {
            // Leaving the splits gives the sidebar back (`AppRouter.setSplitsTab`); hide it again
            // once that is done on screen, or the router's own restore would undo it.
            _ = try await waitUntil(timing.stateTimeout) {
                screen.session.splitPanes.isEmpty && (forced || router.columnVisibility != .detailOnly)
            }
            _ = try await settledSidebar(in: rootWindow)
            router.columnVisibility = .detailOnly
            _ = try await settledSidebar(in: rootWindow)
        }
        return StepResult(
            ok: shown && autoHidden && views.count == 3 && legible && docked && rearmed && focus.count == 4 && kept
                && disarmed,
            details: "pane=\(first.pane) splits=\(splitPanes.count) views=\(views.count)"
                + " font_pt=\(fontSize.map { String(format: "%.3f", Double($0)) } ?? "-")"
                + " sidebar_before=\(sidebarBefore == .detailOnly ? "hidden" : "shown")"
                + " sidebar_ui_before=\(sidebarAtStart.rawValue) sidebar=\(sidebar)"
                + " sidebar_ui=\(sidebarOnScreen.rawValue) docked=\(Self.yesNo(docked))"
                + " focus=\(focus.map { String($0.pane) }.joined(separator: ",")) rearmed=\(Self.yesNo(rearmed))"
                + " splits_kept=\(Self.yesNo(kept)) disarmed=\(Self.yesNo(disarmed))")
    }

    /// The split layout's sidebar as UIKit shows it (§7.7).
    enum SidebarOnScreen: String, Equatable {
        case shown
        case hidden
        /// The split view is between the two (an animated show or hide).
        case moving
        /// No expanded split view in the window.
        case noSplitView = "none"
    }

    /// The sidebar of the split view in `window` (SwiftUI's `NavigationSplitView` is a
    /// `UISplitViewController`): `.secondaryOnly` is hidden, any other display mode shows it.
    static func sidebarOnScreen(in window: UIWindow?) -> SidebarOnScreen {
        var controllers = window?.rootViewController.map { [$0] } ?? []
        var index = 0
        while index < controllers.count {
            let controller = controllers[index]
            index += 1
            if let split = controller as? UISplitViewController, !split.isCollapsed {
                if split.transitionCoordinator != nil { return .moving }
                return split.displayMode == .secondaryOnly ? .hidden : .shown
            }
            controllers += controller.children
        }
        return .noSplitView
    }

    /// The sidebar on screen once it has stopped changing (bounded by the state timeout).
    private func settledSidebar(in window: UIWindow?) async throws -> SidebarOnScreen {
        try await settled { Self.sidebarOnScreen(in: window) }
    }

    // MARK: Multi-window input lock

    /// Where the app has several scenes (§7.7): this screen (window A) arms the launch pane P and
    /// pastes `windowHeldText`, which reaches the key-echo pane. A second window for P's workspace
    /// opens (`WorkspaceWindows.open`, window B) and shows P too. What follows depends on what the
    /// system does with two windows of the app, which the step finds out instead of assuming:
    /// - `mode=concurrent` (Stage Manager, windowed apps): both scenes are foreground-active within
    ///   the state timeout. A keeps P armed; B arms it, so P's lock moves to B, A's claim is revoked
    ///   and A's chip says another window types.
    /// - `mode=sequential` (iPadOS full-screen apps): B replaces A on screen. A leaves the
    ///   foreground, so it disarms and gives P's lock up (§6.6); B arms P.
    /// In both, the `second-window` pause shows B holding P, B's paste reaches the key-echo pane,
    /// and a send under A's holder is refused and sends nothing. Then B disarms, A comes back to
    /// the foreground (`activateSceneSession`) and disarms, and B's scene is destroyed
    /// (`requestSceneSessionDestruction`) while A is in front: destroying the frontmost scene may
    /// take the app to the Home Screen instead of to A, and an app in the background closes its
    /// connections and is suspended (DESIGN §4.6). Every wait is bounded; the step always logs its
    /// line (`mode=none` when no second window showed). Without several scenes the step is skipped
    /// (`skipped=yes reason=single-scene`).
    func multiWindowLock(
        screen: TerminalExerciseScreen, pane: PaneRef, measured: M2ExerciseMeasurements
    ) async throws -> StepResult {
        let id = "pane=\(pane.pane)"
        guard UIApplication.shared.supportsMultipleScenes else {
            return StepResult(ok: true, details: "\(id) skipped=yes reason=single-scene")
        }
        guard let firstView = try await show(pane, on: screen) else { return Self.notShown(pane) }
        guard let workspace = stores.model.location(of: pane)?.workspace, let commands = hostActor(pane.host)?.commands else {
            return StepResult(ok: false, details: "\(id) reason=no-workspace")
        }
        guard let firstScene = firstView.window?.windowScene else {
            return StepResult(ok: false, details: "\(id) reason=no-scene")
        }

        // Window A holds the pane and types into it.
        let firstArmed = try await dockBar(screen, pane: pane)
        var firstReached = false
        if firstArmed {
            try ensureAllowed()
            screen.input.input([.paste(M2ExercisePlan.windowHeldText)])
            measured.windowPastes.append(M2ExercisePlan.windowHeldText)
            firstReached = try await reached(M2ExercisePlan.windowHeldText, in: screen.session.feed(for: pane))
        }

        // Window B.
        let screensBefore = Set(screens.all.map(\.id))
        let scenesBefore = Set(Self.windowScenes().map(ObjectIdentifier.init))
        WorkspaceWindows.open(WorkspaceWindowRequest(workspace))
        var found: TerminalExerciseScreen?
        _ = try await waitUntil(timing.stateTimeout + timing.stateTimeout + timing.stateTimeout) {
            found = screens.all.lazy.compactMap { $0 as? TerminalExerciseScreen }.first { !screensBefore.contains($0.id) }
            return found != nil
        }
        var secondShown = false
        var secondScene: UIWindowScene?
        if let second = found {
            if second.pane != pane { second.session.go(to: pane) }
            secondShown = try await waitUntil(timing.stateTimeout + timing.stateTimeout) {
                second.pane == pane && second.hasFrame && second.input.isLive && second.paneView != nil
            }
            secondScene = second.paneView?.window?.windowScene
        }
        // Also a scene that opened without reporting a screen, so that it is closed again.
        secondScene = secondScene ?? Self.windowScenes().first { !scenesBefore.contains(ObjectIdentifier($0)) }
        let windows = Self.windowScenes().count

        // Can both be in front at once?
        var bothActive = false
        if found != nil, let secondScene {
            bothActive = try await waitUntil(timing.stateTimeout) {
                firstScene.activationState == .foregroundActive && secondScene.activationState == .foregroundActive
            }
        }
        let mode = found == nil ? "none" : bothActive ? "concurrent" : "sequential"
        var secondActive = bothActive, firstLeft = false, firstReleased = false
        if found != nil, !bothActive {
            secondActive = try await waitUntil(timing.stateTimeout) { secondScene?.activationState == .foregroundActive }
            firstLeft = try await waitUntil(timing.stateTimeout) { firstScene.activationState != .foregroundActive }
            // §6.6: a screen whose scene left the foreground holds nothing.
            firstReleased = try await waitUntil(timing.stateTimeout) {
                screen.input.armedPane == nil && commands.holder(of: pane.pane) == nil
            }
        }

        // B takes the pane.
        var secondArmed = false, revoked = false, chip = false, lastHolds = false
        if let second = found, secondShown, secondActive {
            secondArmed = try await dockBar(second, pane: pane)
            if bothActive {
                revoked = try await waitUntil(timing.stateTimeout) {
                    screen.input.claimedElsewhere == pane && screen.input.armedPane == nil
                }
                chip = screen.input.chipText == TerminalInputText.claimedElsewhereChip
            }
            lastHolds = commands.holder(of: pane.pane) == second.input.holder
        }
        try await pause("second-window")
        var lastReached = false, otherRefused = false
        if let second = found, secondArmed {
            // The holder types: its paste goes out under its grant.
            try ensureAllowed()
            second.input.input([.paste(M2ExercisePlan.windowClaimText)])
            measured.windowPastes.append(M2ExercisePlan.windowClaimText)
            // A send under A's holder, which does not hold the pane: refused before the core.
            try ensureAllowed()
            let refused = !commands.send(.paste(M2ExercisePlan.windowRefusedText), pane: pane.pane, holder: screen.input.holder)
            let feed = second.session.feed(for: pane)
            lastReached = try await reached(M2ExercisePlan.windowClaimText, in: feed)
            let echoed = try await settled { M2ExercisePlan.echoedBytes(in: Self.visibleLines(feed)) }
            otherRefused = refused && !String(decoding: echoed, as: UTF8.self).contains(M2ExercisePlan.windowRefusedText)
        }

        // Back to A, then B goes.
        found?.input.setAccessoryBarRequested(false)
        _ = try await waitUntil(timing.stateTimeout) { found?.input.armedPane == nil }
        _ = try await bringForward(firstScene)
        screen.input.setAccessoryBarRequested(false)
        let disarmed = try await waitUntil(timing.stateTimeout) {
            screen.input.armedPane == nil && found?.input.armedPane == nil && commands.holder(of: pane.pane) == nil
        }
        var closed = false
        if let secondScene {
            let session = secondScene.session
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
            closed = try await waitUntil(timing.stateTimeout + timing.stateTimeout) {
                !UIApplication.shared.openSessions.contains(session) || secondScene.activationState == .unattached
                    || !UIApplication.shared.connectedScenes.contains(secondScene)
            }
        }
        let returned = try await bringForward(firstScene)
        if returned { _ = try await show(pane, on: screen) }

        // With full-screen apps the destroyed session of a background window can stay connected
        // past the wait (iPad run 20260928-095135: closed=no), so `closed` is required only where
        // both windows were in front; the sequential form still logs it.
        let common = secondShown && firstArmed && firstReached && secondArmed && lastHolds && lastReached && otherRefused
            && returned && disarmed
        let ok = switch mode {
        case "concurrent": common && closed && revoked && chip
        case "sequential": common && secondActive && firstLeft && firstReleased
        default: false
        }
        let concurrentOnly = { (value: Bool) in bothActive ? Self.yesNo(value) : "-" }
        let sequentialOnly = { (value: Bool) in mode == "sequential" ? Self.yesNo(value) : "-" }
        return StepResult(
            ok: ok,
            details: "\(id) mode=\(mode) windows=\(windows) second_shown=\(Self.yesNo(secondShown))"
                + " both_active=\(Self.yesNo(bothActive)) first_armed=\(Self.yesNo(firstArmed))"
                + " first_reached=\(Self.yesNo(firstReached)) second_active=\(sequentialOnly(secondActive))"
                + " first_left=\(sequentialOnly(firstLeft)) first_released=\(sequentialOnly(firstReleased))"
                + " second_armed=\(Self.yesNo(secondArmed)) revoked=\(concurrentOnly(revoked))"
                + " chip=\(bothActive ? (chip ? "another-window" : "other") : "-") last_holds=\(Self.yesNo(lastHolds))"
                + " last_reached=\(Self.yesNo(lastReached)) other_refused=\(Self.yesNo(otherRefused))"
                + " returned=\(Self.yesNo(returned)) disarmed=\(Self.yesNo(disarmed)) closed=\(Self.yesNo(closed))")
    }

    /// The app's connected window scenes.
    private static func windowScenes() -> [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }

    /// Whether `text`, as one bracketed paste, reached the key-echo pane `feed` shows (bounded by
    /// the state timeout).
    private func reached(_ text: String, in feed: TerminalPaneFeed) async throws -> Bool {
        let bracketed = Array(("\u{1B}[200~" + text + "\u{1B}[201~").utf8)
        return try await waitUntil(timing.stateTimeout) {
            Self.endsWithTail(M2ExercisePlan.echoedBytes(in: Self.visibleLines(feed)), of: bracketed)
        }
    }

    /// Asks the system to bring `scene` to the foreground unless it is there; true once it is
    /// foreground-active (bounded by twice the state timeout).
    private func bringForward(_ scene: UIWindowScene) async throws -> Bool {
        if scene.activationState != .foregroundActive, scene.activationState != .unattached {
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: scene.session))
        }
        return try await waitUntil(timing.stateTimeout + timing.stateTimeout) { scene.activationState == .foregroundActive }
    }
}
#endif
