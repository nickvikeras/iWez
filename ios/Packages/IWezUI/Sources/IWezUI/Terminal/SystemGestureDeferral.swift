#if canImport(UIKit)
import SwiftUI
import UIKit

/// The window root's side of the bottom-edge deferral (DESIGN §7.3, System conflicts): UIKit asks
/// the window's root controller which edges defer system gestures, following
/// `childForScreenEdgesDeferringSystemGestures` down to the controller that answers.
///
/// The root of a SwiftUI scene is SwiftUI's own hosting controller, and the terminal lives in a
/// pushed (or detail-column) destination hosted by another controller below it, so the hook gives
/// the root's class a `childForScreenEdgesDeferringSystemGestures` that returns the terminal's
/// deferring controller (``TerminalGestureDeferralHost``) while that controller defers and sits in
/// the root's window, and the class's own answer otherwise. A terminal installs the hook on its
/// window's root when it appears, and calls `setNeedsUpdateOfScreenEdgesDeferringSystemGestures()`
/// on that root whenever its answer changes.
///
/// `diagnostics` receives `system-gestures deferred=bottom` or `system-gestures deferred=none`
/// each time the answer UIKit reads from a window's root changes (the first answer after launch
/// counts as `none`), so a device log shows the system took the deferral.
public enum SystemGestureDeferral {
    /// Receives one line per change of a root's answer (agent runs only: the app sets it in Debug
    /// and Profile builds).
    @MainActor public static var diagnostics: (@MainActor (String) -> Void)?

    /// The classes whose `childForScreenEdgesDeferringSystemGestures` answers through the hook.
    @MainActor private static var hookedClasses: Set<ObjectIdentifier> = []
    /// Every terminal's deferring controller that has appeared, held weakly.
    @MainActor private static let controllers = NSHashTable<TerminalGestureDeferralHost.Controller>.weakObjects()
    /// The last answer each root gave UIKit (true: a terminal's controller deferring the bottom edge).
    @MainActor private static let lastAnswers = NSMapTable<UIViewController, NSNumber>.weakToStrongObjects()

    /// Hooks the class of `root` (once per class) and remembers `controller` as a terminal that may
    /// defer the bottom edge in `root`'s window.
    @MainActor
    static func install(on root: UIViewController, for controller: TerminalGestureDeferralHost.Controller) {
        controllers.add(controller)
        guard let rootClass = object_getClass(root), hookedClasses.insert(ObjectIdentifier(rootClass)).inserted else {
            return
        }
        let selector = #selector(getter: UIViewController.childForScreenEdgesDeferringSystemGestures)
        guard let method = class_getInstanceMethod(rootClass, selector) else { return }
        typealias Getter = @convention(c) (UIViewController, Selector) -> UIViewController?
        let classAnswer = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let answer: @convention(block) (UIViewController) -> UIViewController? = { controller in
            MainActor.assumeIsolated { deferringChild(of: controller) } ?? classAnswer(controller, selector)
        }
        let implementation = imp_implementationWithBlock(answer)
        // Adding overrides an inherited getter for this class only; a getter the class defines
        // itself is replaced, and `classAnswer` keeps its implementation.
        if !class_addMethod(rootClass, selector, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }

    /// The terminal controller that defers the bottom edge in `controller`'s window when
    /// `controller` is that window's root, nil otherwise. Logs a change of the root's answer.
    @MainActor
    private static func deferringChild(of controller: UIViewController) -> UIViewController? {
        guard let window = controller.viewIfLoaded?.window, window.rootViewController === controller else { return nil }
        let child = controllers.allObjects.last { candidate in
            candidate.defersBottomEdge && candidate.viewIfLoaded?.window === window && candidate.isDescendant(of: controller)
        }
        let deferred = child != nil
        if (lastAnswers.object(forKey: controller)?.boolValue ?? false) != deferred {
            lastAnswers.setObject(NSNumber(value: deferred), forKey: controller)
            diagnostics?("system-gestures deferred=\(deferred ? "bottom" : "none")")
        }
        return child
    }
}

/// The terminal's view controller for the bottom-edge deferral (§7.3): returns `[.bottom]` from
/// `preferredScreenEdgesDeferringSystemGestures` while `defersBottomEdge` holds, so the first
/// swipe up across the docked accessory bar only reveals the home indicator. The window's root
/// reaches it through ``SystemGestureDeferral``. SwiftUI's `.defersSystemGestures(on:)` is not
/// used: SwiftUI documents no path from a preference set inside a pushed destination's own
/// hosting controller to the scene's root, which is the controller UIKit asks.
struct TerminalGestureDeferralHost: UIViewControllerRepresentable {
    /// The accessory bar is docked at the bottom with the keyboard hidden.
    let defersBottomEdge: Bool

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.defersBottomEdge = defersBottomEdge
    }

    final class Controller: UIViewController {
        /// The root this controller was last shown under; kept to ask it again once the
        /// controller has left the window.
        private weak var root: UIViewController?

        var defersBottomEdge = false {
            didSet {
                guard defersBottomEdge != oldValue else { return }
                setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
                requestRootUpdate()
            }
        }

        override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
            defersBottomEdge ? .bottom : []
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let windowRoot = view.window?.rootViewController {
                root = windowRoot
                SystemGestureDeferral.install(on: windowRoot, for: self)
            }
            requestRootUpdate()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            requestRootUpdate()
        }

        /// Whether `ancestor` is this controller or holds it through `parent` links.
        func isDescendant(of ancestor: UIViewController) -> Bool {
            var controller: UIViewController? = self
            while let current = controller {
                if current === ancestor { return true }
                controller = current.parent
            }
            return false
        }

        private func requestRootUpdate() {
            (viewIfLoaded?.window?.rootViewController ?? root)?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        }
    }
}
#endif
