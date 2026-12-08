import Foundation
import IWezModel
import LocalAuthentication
import Observation

/// Result of one authentication attempt.
public enum AppLockOutcome: Sendable, Hashable {
    case success
    case failed(String)
    /// The device has no passcode (so no biometrics either): nothing can gate the app.
    case unavailable(String)
}

/// Face ID, else the device passcode (§6.3, U12).
public enum DeviceOwnerAuthentication {
    public static func authenticate(reason: String) async -> AppLockOutcome {
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            do {
                let ok = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
                return ok ? .success : .failed("Not authenticated.")
            } catch let failure as LAError where failure.code == .userFallback {
                // "Enter Passcode" on the Face ID sheet.
                return await passcode(reason: reason)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        return await passcode(reason: reason)
    }

    private static func passcode(reason: String) async -> AppLockOutcome {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // Only a device without a passcode opens unlocked; any other reason keeps the lock.
            if let error, error.domain == LAErrorDomain, error.code == LAError.Code.passcodeNotSet.rawValue {
                return .unavailable(error.localizedDescription)
            }
            return .failed(error?.localizedDescription ?? "Authentication is not available.")
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .success : .failed("Not authenticated.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

public enum AppLockPolicy {
    /// True when the app was in the background for at least `minutes`.
    public static func needsUnlock(backgroundedAt: Date, now: Date, minutes: Int) -> Bool {
        now.timeIntervalSince(backgroundedAt) >= TimeInterval(minutes * 60)
    }
}

/// The app lock (§6.3, U12, §7.7): one for the app, shared by every scene, so Face ID gates the
/// app rather than each window. Locked at launch and after `AppSettings.appLockMinutes` with every
/// scene in the background; a window opened or restored while the app is unlocked opens unlocked.
///
/// Each scene reports its own transitions with an identity of its choosing. A scene's content is
/// shown only while `showsContent(in:)` is true: a scene conceals its own content from entering
/// the background until it is active again, and every scene stays concealed from the last one
/// leaving the foreground until the timeout check on the next return, so neither the app switcher
/// nor a late check ever shows it. At most one authentication runs at a time.
@MainActor
@Observable
public final class AppLock {
    public enum State: Sendable, Hashable {
        case unlocked
        /// Every scene left the foreground at the date; not yet checked against the timeout.
        case concealed(since: Date)
        case locked
        case authenticating
    }

    public private(set) var state: State
    /// Why the last attempt failed, or why no lock is possible.
    public private(set) var message: String?
    /// The debug skip is active: the app never locks this run.
    public let isSkipped: Bool
    /// Scenes in the background since they last were active: each conceals its own content.
    private var backgroundScenes: Set<UUID> = []

    @ObservationIgnored private let settings: AppSettings
    /// Nil when the lock is skipped, so no path can reach LocalAuthentication in that run.
    @ObservationIgnored private let authenticate: (@MainActor () async -> AppLockOutcome)?
    @ObservationIgnored private let now: @MainActor () -> Date
    /// Prompt without a tap: at launch and when a background timeout expires, never again after a
    /// failed or cancelled attempt (the sheet going away makes the scene active again).
    @ObservationIgnored private var promptsAutomatically: Bool
    /// Scenes active since they last entered the background; the app is in the background once
    /// this is empty again.
    @ObservationIgnored private var foregroundScenes: Set<UUID> = []

    public init(
        settings: AppSettings,
        launchOptions: LaunchOptions,
        authenticate: @escaping @MainActor () async -> AppLockOutcome = {
            await DeviceOwnerAuthentication.authenticate(reason: "Unlock iWez")
        },
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.settings = settings
        self.now = now
        isSkipped = launchOptions.skipAppLock
        self.authenticate = isSkipped ? nil : authenticate
        state = isSkipped ? .unlocked : .locked
        promptsAutomatically = !isSkipped
    }

    /// Whether `scene` may show the app's content.
    public func showsContent(in scene: UUID) -> Bool {
        state == .unlocked && !backgroundScenes.contains(scene)
    }

    /// The lock itself covers every scene (locked, or asking for Face ID), not a background trip's
    /// concealment.
    public var isLocked: Bool {
        state == .locked || state == .authenticating
    }

    public func sceneDidEnterBackground(_ scene: UUID) {
        guard !isSkipped else { return }
        backgroundScenes.insert(scene)
        leaveForeground(scene)
    }

    /// The scene is gone (its window closed): it no longer keeps the app in the foreground.
    public func sceneDidDisconnect(_ scene: UUID) {
        guard !isSkipped else { return }
        backgroundScenes.remove(scene)
        leaveForeground(scene)
    }

    /// `scene` became active: unconceal, or lock and prompt once for the whole app.
    public func sceneDidBecomeActive(_ scene: UUID) async {
        foregroundScenes.insert(scene)
        backgroundScenes.remove(scene)
        switch state {
        case let .concealed(since):
            if AppLockPolicy.needsUnlock(backgroundedAt: since, now: now(), minutes: settings.appLockMinutes) {
                state = .locked
                promptsAutomatically = true
            } else {
                state = .unlocked
                return
            }
        case .locked:
            break
        case .unlocked, .authenticating:
            return
        }
        guard promptsAutomatically else { return }
        await unlock()
    }

    /// One authentication attempt (also the lock screen's Unlock button); none while another runs.
    public func unlock() async {
        guard state == .locked, let authenticate else { return }
        promptsAutomatically = false
        state = .authenticating
        switch await authenticate() {
        case .success:
            message = nil
            state = .unlocked
        case let .unavailable(reason):
            message = "App lock unavailable: \(reason)"
            state = .unlocked
        case let .failed(reason):
            message = reason
            state = .locked
        }
    }

    /// The background timeout starts when the last foreground scene leaves.
    private func leaveForeground(_ scene: UUID) {
        guard foregroundScenes.remove(scene) != nil, foregroundScenes.isEmpty, state == .unlocked else { return }
        state = .concealed(since: now())
    }
}
