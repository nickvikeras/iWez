#if canImport(AppKit)
import AppKit
#endif
import Foundation
import IWezModel
import SwiftUI
import Testing
@testable import IWezUI

@MainActor
private final class LockHarness {
    var now = Date(timeIntervalSince1970: 1_790_000_000)
    var outcomes: [AppLockOutcome]
    var prompts = 0
    /// Prompts wait for `releasePrompt()` (Face ID on screen).
    var holdsPrompts = false
    private var heldPrompt: CheckedContinuation<AppLockOutcome, Never>?
    let settings: AppSettings
    private(set) var lock: AppLock!

    init(outcomes: [AppLockOutcome], minutes: Int = 5, arguments: [String] = [], agentRunOptionsAllowed: Bool = true) {
        self.outcomes = outcomes
        settings = AppSettings(defaults: UserDefaults(suiteName: "iwez-ui-lock-\(UUID().uuidString)")!)
        settings.appLockMinutes = minutes
        lock = AppLock(
            settings: settings,
            launchOptions: LaunchOptions(arguments: arguments, agentRunOptionsAllowed: agentRunOptionsAllowed),
            authenticate: { [unowned self] in
                self.prompts += 1
                if self.holdsPrompts {
                    return await withCheckedContinuation { self.heldPrompt = $0 }
                }
                return self.nextOutcome()
            },
            now: { [unowned self] in self.now }
        )
    }

    func releasePrompt() {
        heldPrompt?.resume(returning: nextOutcome())
        heldPrompt = nil
    }

    private func nextOutcome() -> AppLockOutcome {
        outcomes.isEmpty ? .failed("no outcome") : outcomes.removeFirst()
    }
}

@MainActor
@Suite struct AppLockTests {
    @Test func launchLocksAndPromptsOnce() async {
        let h = LockHarness(outcomes: [.success])
        let scene = UUID()
        #expect(!h.lock.showsContent(in: scene))
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.lock.showsContent(in: scene))
        #expect(h.prompts == 1)
    }

    @Test func aFailedPromptWaitsForTheUnlockButton() async {
        let h = LockHarness(outcomes: [.failed("Canceled by user."), .success])
        let scene = UUID()
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.lock.state == .locked)
        #expect(h.lock.message == "Canceled by user.")
        // The Face ID sheet going away makes the scene active again: no second prompt.
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.prompts == 1)
        await h.lock.unlock()
        #expect(h.lock.showsContent(in: scene))
        #expect(h.lock.message == nil)
    }

    @Test func contentIsConcealedInTheBackgroundAndShownAgainBeforeTheTimeout() async {
        let h = LockHarness(outcomes: [.success], minutes: 5)
        let scene = UUID()
        await h.lock.sceneDidBecomeActive(scene)
        h.lock.sceneDidEnterBackground(scene)
        #expect(!h.lock.showsContent(in: scene))
        h.now += 4 * 60 + 59
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.lock.showsContent(in: scene))
        #expect(h.prompts == 1)
    }

    @Test func theTimeoutLocksAndPrompts() async {
        let h = LockHarness(outcomes: [.success, .success], minutes: 5)
        let scene = UUID()
        await h.lock.sceneDidBecomeActive(scene)
        h.lock.sceneDidEnterBackground(scene)
        h.now += 5 * 60
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.prompts == 2)
        #expect(h.lock.showsContent(in: scene))
    }

    @Test func zeroMinutesLocksOnEveryReturn() async {
        let h = LockHarness(outcomes: [.success, .failed("no")], minutes: 0)
        let scene = UUID()
        await h.lock.sceneDidBecomeActive(scene)
        h.lock.sceneDidEnterBackground(scene)
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.lock.state == .locked)
    }

    @Test func aWindowOpenedWhileTheAppIsUnlockedOpensUnlocked() async {
        let h = LockHarness(outcomes: [.success], minutes: 0)
        let first = UUID()
        await h.lock.sceneDidBecomeActive(first)
        let second = UUID()
        #expect(h.lock.showsContent(in: second))
        await h.lock.sceneDidBecomeActive(second)
        #expect(h.lock.showsContent(in: second))
        #expect(h.prompts == 1)
    }

    @Test func oneSceneInTheBackgroundConcealsOnlyItself() async {
        let h = LockHarness(outcomes: [.success], minutes: 0)
        let first = UUID(), second = UUID()
        await h.lock.sceneDidBecomeActive(first)
        await h.lock.sceneDidBecomeActive(second)
        h.lock.sceneDidEnterBackground(second)
        #expect(!h.lock.showsContent(in: second))
        #expect(h.lock.showsContent(in: first))
        // The app never left the foreground, so even a zero timeout has not started.
        h.now += 3600
        await h.lock.sceneDidBecomeActive(second)
        #expect(h.lock.showsContent(in: second))
        #expect(h.prompts == 1)
    }

    @Test func theTimeoutAfterTheLastSceneLeavesLocksEveryWindowAndPromptsOnce() async throws {
        let h = LockHarness(outcomes: [.success, .success, .success], minutes: 5)
        let first = UUID(), second = UUID()
        await h.lock.sceneDidBecomeActive(first)
        await h.lock.sceneDidBecomeActive(second)
        h.lock.sceneDidEnterBackground(first)
        // The timeout counts from the last scene leaving the foreground.
        h.now += 10 * 60
        h.lock.sceneDidEnterBackground(second)
        h.now += 4 * 60
        await h.lock.sceneDidBecomeActive(first)
        #expect(h.lock.showsContent(in: first))
        #expect(h.prompts == 1)

        h.lock.sceneDidEnterBackground(first)
        h.now += 5 * 60
        // A window the system connects meanwhile shows nothing before the check.
        let restored = UUID()
        #expect(!h.lock.showsContent(in: restored))
        h.holdsPrompts = true
        // A prompt the test stops waiting for is let go, so no task stays suspended on it.
        defer { h.releasePrompt() }
        let firstActive = Task { await h.lock.sceneDidBecomeActive(first) }
        for _ in 0..<10_000 where h.lock.state != .authenticating { await Task.yield() }
        try #require(h.lock.state == .authenticating, "the first window's return did not prompt")
        // The other window becomes active while Face ID is up: no second prompt.
        await h.lock.sceneDidBecomeActive(second)
        await h.lock.unlock()
        #expect(h.prompts == 2)
        #expect(!h.lock.showsContent(in: second))
        h.releasePrompt()
        await firstActive.value
        #expect(h.prompts == 2)
        #expect(h.lock.showsContent(in: first))
        #expect(h.lock.showsContent(in: second))
        #expect(h.lock.showsContent(in: restored))
    }

    @Test func noPasscodeLeavesTheAppOpenWithAReason() async {
        let h = LockHarness(outcomes: [.unavailable("Passcode not set.")])
        let scene = UUID()
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.lock.showsContent(in: scene))
        #expect(h.lock.message == "App lock unavailable: Passcode not set.")
    }

    @Test func agentRunSkipNeverInvokesTheAuthenticator() async {
        let h = LockHarness(outcomes: [.success, .success, .success], minutes: 0, arguments: ["-iwez.skipAppLock", "YES"])
        let scene = UUID()
        #expect(h.lock.isSkipped)
        #expect(h.lock.showsContent(in: scene))
        // Launch, then two background → foreground cycles well past the timeout, the last window
        // closing and a new one opening, then the Unlock button's action: none of them may lock
        // or authenticate.
        await h.lock.sceneDidBecomeActive(scene)
        for _ in 0..<2 {
            h.lock.sceneDidEnterBackground(scene)
            #expect(h.lock.showsContent(in: scene))
            h.now += 3600
            await h.lock.sceneDidBecomeActive(scene)
            #expect(h.lock.showsContent(in: scene))
        }
        h.lock.sceneDidDisconnect(scene)
        h.now += 3600
        let next = UUID()
        await h.lock.sceneDidBecomeActive(next)
        #expect(h.lock.showsContent(in: next))
        await h.lock.unlock()
        #expect(h.lock.state == .unlocked)
        #expect(h.prompts == 0)
        let fresh = LockHarness(outcomes: [])
        #expect(!fresh.lock.isSkipped)
        #expect(!fresh.lock.showsContent(in: scene))
    }

    @Test func releaseBuildsIgnoreTheSkip() async {
        let h = LockHarness(
            outcomes: [.success], arguments: ["-iwez.skipAppLock", "YES"], agentRunOptionsAllowed: false)
        let scene = UUID()
        #expect(!h.lock.isSkipped)
        #expect(!h.lock.showsContent(in: scene))
        await h.lock.sceneDidBecomeActive(scene)
        #expect(h.prompts == 1)
    }
}

#if canImport(AppKit)
/// What the content under the lock cover saw: `instance` is its `@State`, so a new instance means
/// the content was rebuilt and lost its state (the paged pane, a host-setup draft).
@MainActor
private final class CoveredContentLog {
    var appeared: [UUID] = []
    var disappeared: [UUID] = []
    var phases: [ScenePhase] = []
    var phaseInstances: Set<UUID> = []
}

private struct StatefulContent: View {
    let log: CoveredContentLog
    @State private var instance = UUID()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .onAppear { log.appeared.append(instance) }
            .onDisappear { log.disappeared.append(instance) }
            .onChange(of: scenePhase, initial: true) { _, phase in
                log.phases.append(phase)
                log.phaseInstances.insert(instance)
            }
    }
}

private struct LockedContent: View {
    let lock: AppLock
    let scene: UUID
    let log: CoveredContentLog

    var body: some View {
        AppLockCover(covers: !lock.showsContent(in: scene)) {
            StatefulContent(log: log)
        } cover: {
            Color.black
        }
        // A test host's window has no active scene: stand in for the scene once it is active
        // again, the moment the lock decides between concealed, locked and unlocked.
        .environment(\.scenePhase, .active)
    }
}

@MainActor
@Suite struct AppLockCoverTests {
    /// Lets SwiftUI apply the lock's latest state to the hosted views.
    private func render(_ window: NSWindow) async throws {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func backgroundTripsKeepTheContentAndItsState() async throws {
        let h = LockHarness(outcomes: [.success, .success], minutes: 5)
        let log = CoveredContentLog()
        let scene = UUID()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LockedContent(lock: h.lock, scene: scene, log: log))
        defer { window.close() }

        await h.lock.sceneDidBecomeActive(scene)
        try await render(window)
        #expect(log.appeared.count == 1)
        #expect(log.phases.last == .active)

        // Shorter than the timeout: concealed, then shown again.
        h.lock.sceneDidEnterBackground(scene)
        try await render(window)
        #expect(log.phases.last == .inactive)
        h.now += 4 * 60
        await h.lock.sceneDidBecomeActive(scene)
        try await render(window)
        #expect(log.phases.last == .active)

        // Past the timeout: locked, then unlocked.
        h.lock.sceneDidEnterBackground(scene)
        h.now += 10 * 60
        await h.lock.sceneDidBecomeActive(scene)
        try await render(window)
        #expect(h.prompts == 2)
        #expect(log.phases.last == .active)

        #expect(log.appeared.count == 1)
        #expect(log.disappeared.isEmpty)
        #expect(log.phaseInstances.count == 1)
    }
}
#endif

@MainActor
@Suite struct AppSettingsTests {
    @Test func valuesPersistAcrossInstancesWithFiveMinuteDefault() {
        let defaults = UserDefaults(suiteName: "iwez-ui-settings-\(UUID().uuidString)")!
        let first = AppSettings(defaults: defaults)
        #expect(first.appLockMinutes == 5)
        #expect(!first.pduTrace)
        #expect(!first.autoResizeToPhone, "resize to phone asks first unless the user turns this on")
        first.appLockMinutes = 15
        first.pduTrace = true
        first.autoResizeToPhone = true
        let second = AppSettings(defaults: defaults)
        #expect(second.appLockMinutes == 15)
        #expect(second.pduTrace)
        #expect(second.autoResizeToPhone)
    }
}
