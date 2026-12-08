import Foundation
import Observation

/// Persisted user settings (M0 subset, §7.2 item 4). Launch options are never written here.
@MainActor
@Observable
public final class AppSettings {
    public static let appLockMinutesKey = "iwez.appLockMinutes"
    public static let pduTraceKey = "iwez.pduTrace"
    public static let twoFingerTabSwipeKey = "iwez.gestures.twoFingerTabSwipe"
    public static let pinchToOverviewKey = "iwez.gestures.pinchToOverview"
    public static let autoResizeToPhoneKey = "iwez.autoResizeToPhone"
    public static let defaultAppLockMinutes = 5
    /// The choices Settings offers; 0 locks as soon as the app returns from the background.
    public static let appLockMinuteChoices = [0, 1, 5, 15, 60]

    @ObservationIgnored private let defaults: UserDefaults
    /// Inside ``withRunScopedGestureSwitches(_:)``: the gesture switches change for this process
    /// only and are not written to `defaults`.
    @ObservationIgnored private var gestureSwitchesRunScoped = false

    /// Minutes in the background after which the app asks for Face ID again (§6.3, U12).
    public var appLockMinutes: Int {
        didSet { defaults.set(appLockMinutes, forKey: Self.appLockMinutesKey) }
    }

    /// Write every outgoing PDU to this run's trace file (§4.3 debug setting).
    public var pduTrace: Bool {
        didSet { defaults.set(pduTrace, forKey: Self.pduTraceKey) }
    }

    /// A 2-finger horizontal swipe on the content pages tabs while the view cannot pan
    /// horizontally (§7.3 prototype gesture; off by default).
    public var twoFingerTabSwipe: Bool {
        didSet {
            guard !gestureSwitchesRunScoped else { return }
            defaults.set(twoFingerTabSwipe, forKey: Self.twoFingerTabSwipeKey)
        }
    }

    /// Pinching in well past fit-width opens the workspace overview (§7.3 prototype gesture; off
    /// by default).
    public var pinchToOverview: Bool {
        didSet {
            guard !gestureSwitchesRunScoped else { return }
            defaults.set(pinchToOverview, forKey: Self.pinchToOverviewKey)
        }
    }

    /// Resize the pane the terminal screen shows to this device without asking, once per showing
    /// (§10.6, `AutoPhoneResize`; off by default).
    public var autoResizeToPhone: Bool {
        didSet { defaults.set(autoResizeToPhone, forKey: Self.autoResizeToPhoneKey) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appLockMinutes = (defaults.object(forKey: Self.appLockMinutesKey) as? Int).map { max(0, $0) }
            ?? Self.defaultAppLockMinutes
        pduTrace = defaults.bool(forKey: Self.pduTraceKey)
        twoFingerTabSwipe = defaults.bool(forKey: Self.twoFingerTabSwipeKey)
        pinchToOverview = defaults.bool(forKey: Self.pinchToOverviewKey)
        autoResizeToPhone = defaults.bool(forKey: Self.autoResizeToPhoneKey)
    }

    /// Runs `body` with the gesture switches scoped to it: what it sets takes effect in this
    /// process (the pane views read it as they read a Settings toggle) but is never saved, and both
    /// switches get back the values they had, however `body` ends. An agent-run exercise sets them
    /// this way, so a run, even one cut short, never changes the user's choices (§7.3, RUN-14's
    /// off-by-default rule).
    public func withRunScopedGestureSwitches<Value>(
        _ body: @MainActor () async throws -> Value
    ) async rethrows -> Value {
        let saved = (twoFingerTabSwipe, pinchToOverview)
        let outer = gestureSwitchesRunScoped
        gestureSwitchesRunScoped = true
        defer {
            twoFingerTabSwipe = saved.0
            pinchToOverview = saved.1
            gestureSwitchesRunScoped = outer
        }
        return try await body()
    }
}
