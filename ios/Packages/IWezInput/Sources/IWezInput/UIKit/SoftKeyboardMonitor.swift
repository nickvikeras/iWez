#if canImport(UIKit)
import Observation
import UIKit

/// Whether a keyboard frame is on screen (the soft keyboard with the accessory bar above it), for
/// §6.6 arming, from UIKit's keyboard notifications. With a hardware keyboard in use iOS can still
/// report a frame (the input-assistant strip, or the accessory bar alone while the key-input view
/// has not yet learned of the hardware keyboard), and hardware presses can hide and show it; the
/// terminal's input controller tells that short frame from a soft keyboard's by its height.
@MainActor
@Observable
public final class SoftKeyboardMonitor {
    /// The height of the part of the keyboard frame inside the screen; 0 while hidden. Over a
    /// hardware keyboard iOS can report a full-height frame mostly below the screen's bottom edge,
    /// with only the input-assistant strip showing.
    public private(set) var visibleHeight: CGFloat = 0
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []

    public init(center: NotificationCenter = .default) {
        self.center = center
        observers.append(center.addObserver(for: UIResponder.KeyboardWillChangeFrameMessage.self) { [weak self] message in
            self?.keyboardChanged(frame: message.endFrame, screenBounds: message.screen.bounds)
        })
        observers.append(center.addObserver(for: UIResponder.KeyboardWillHideMessage.self) { [weak self] message in
            self?.keyboardChanged(frame: .zero, screenBounds: message.screen.bounds)
        })
    }

    isolated deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    private func keyboardChanged(frame: CGRect, screenBounds: CGRect) {
        let onScreen = frame.intersection(screenBounds)
        let isVisible = onScreen.height > 0 && onScreen.width > 0
        visibleHeight = isVisible ? onScreen.height : 0
    }
}
#endif
