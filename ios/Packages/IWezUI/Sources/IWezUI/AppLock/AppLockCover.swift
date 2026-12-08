import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The app lock's opaque cover over the app's content (§6.3). The content stays mounted underneath,
/// so a trip to the background keeps every screen's state (the paged pane, zoom and scroll, a
/// host-setup draft). While covered, the content is hidden from accessibility and from touches,
/// and it sees the scene as at most `.inactive`, so no pane counts as viewed under the cover (§4.7).
/// `.accessibilityHidden` does not reach the UIKit views a representable hosts (the terminal's
/// rows stay readable through its accessibility value and its subviews), so each representable
/// also hides its view with `hide(whileCovered:)` from `isCoveredByAppLock`. Nor does it reach
/// what a navigation stack hosts in its UIKit controllers: the root hides each stack root,
/// destination and split detail, and the terminal screen its toolbar items.
/// Presentations the content owns (sheets, dialogs) sit above any cover: they hide themselves with
/// `Binding.hidden(whileCovered:)` and `isCoveredByAppLock`.
struct AppLockCover<Content: View, Cover: View>: View {
    let covers: Bool
    @ViewBuilder let content: Content
    @ViewBuilder let cover: Cover

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            content
                .environment(\.scenePhase, covers ? min(scenePhase, .inactive) : scenePhase)
                .environment(\.isCoveredByAppLock, covers)
                .accessibilityHidden(covers)
                .allowsHitTesting(!covers)
            if covers {
                cover
                    .accessibilityAddTraits(.isModal)
            }
        }
    }
}

extension EnvironmentValues {
    /// The app lock covers this view (§6.3): the lock itself, or a background trip's concealment.
    @Entry var isCoveredByAppLock = false
    /// The lock itself covers this view (`AppLock.isLocked`), not a background trip's
    /// concealment; the root sets it.
    @Entry var isLockedByAppLock = false
}

#if canImport(UIKit)
extension UIView {
    /// Hides this UIKit view, and with it every accessibility element inside it, while the app lock
    /// covers it. The cover is opaque, so nothing on screen changes.
    func hide(whileCovered covered: Bool) {
        isHidden = covered
    }
}
#endif

extension Binding where Value == Bool {
    /// Presents only while the app lock does not cover the presenting view; a presentation the
    /// cover hid shows again after unlock.
    func hidden(whileCovered covered: Bool) -> Binding<Bool> {
        Binding(
            get: { wrappedValue && !covered },
            set: { if !covered { wrappedValue = $0 } }
        )
    }
}

extension Binding {
    /// `hidden(whileCovered:)` for a presentation driven by an optional item: nil while the app
    /// lock covers the presenting view, and the item comes back after unlock.
    func hidden<Item>(whileCovered covered: Bool) -> Binding<Item?> where Value == Item? {
        Binding<Item?>(
            get: { covered ? nil : wrappedValue },
            set: { if !covered { wrappedValue = $0 } }
        )
    }
}
