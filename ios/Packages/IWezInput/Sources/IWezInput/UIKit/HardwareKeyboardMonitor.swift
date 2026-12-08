#if canImport(UIKit)
import Foundation
import GameController
import Observation

/// Whether a hardware keyboard is attached (§6.6 arming, §7.5 the accessory bar hides), from
/// `GCKeyboard.coalesced`, the GameController connect and disconnect notifications, and the
/// hardware key presses the key-input view reports: a press proves a keyboard is attached even
/// while GameController reports none (it may report a keyboard only after its first key, and
/// synthesized presses come from no device), until the next disconnect notification.
@MainActor
@Observable
public final class HardwareKeyboardMonitor {
    public private(set) var isAttached: Bool
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    public init(center: NotificationCenter = .default) {
        self.center = center
        isAttached = GCKeyboard.coalesced != nil
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    /// A hardware key was pressed.
    public func keyPressed() {
        if !isAttached { isAttached = true }
    }

    isolated deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    private func refresh() {
        isAttached = GCKeyboard.coalesced != nil
    }
}
#endif
