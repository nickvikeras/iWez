#if canImport(UIKit)
import AuthenticationServices
import IWezModel
import SwiftUI
import UIKit

/// A browser login as an `ASWebAuthenticationSession` sheet (§4.9). Safari would take the app to
/// the background, where iOS suspends it and with it the loopback forward that the login's
/// redirect needs; the sheet keeps the app in the foreground. It is not ephemeral, so it shares
/// Safari's cookies: a signed-in identity provider session or an authenticator app keeps working. The
/// system asks once per sheet whether the app may use the URL's site to sign in.
///
/// Its callback scheme is one nothing redirects to: the login finishes on the host, when the
/// program there gets its loopback redirect, and `BrowserLoginController` then closes the sheet.
@MainActor
final class WebAuthenticationLoginSession: NSObject, BrowserLoginSession, ASWebAuthenticationPresentationContextProviding {
    static let callbackScheme = "iwez-login-done"

    private let window: UIWindow
    private var session: ASWebAuthenticationSession?

    private init(window: UIWindow) {
        self.window = window
    }

    /// Presents `url` over `window`; nil when the system would not start the session. `onEnd` runs
    /// once the sheet is gone: the user closed it, or `cancel()` closed it.
    static func start(url: URL, window: UIWindow, onEnd: @escaping @MainActor () -> Void) -> WebAuthenticationLoginSession? {
        let login = WebAuthenticationLoginSession(window: window)
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme)) { _, _ in
            Task { @MainActor in onEnd() }
        }
        session.presentationContextProvider = login
        session.prefersEphemeralWebBrowserSession = false
        login.session = session
        guard session.start() else { return nil }
        return login
    }

    func cancel() {
        session?.cancel()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window
    }
}

/// Shows the waiting browser login (§4.9) from this scene, over this scene's window, while the
/// scene is active and the app lock shows its content. Every scene carries it; the first one able
/// to show a request takes it from the store.
struct BrowserLoginPresentation: ViewModifier {
    let controller: BrowserLoginController
    let store: BrowserLoginStore
    let canShow: Bool
    let window: @MainActor () -> UIWindow?

    func body(content: Content) -> some View {
        content
            .onChange(of: store.pending?.id, initial: true) { showWaiting() }
            .onChange(of: canShow) { showWaiting() }
    }

    private func showWaiting() {
        guard canShow, store.pending != nil, let window = window(), let request = store.take() else { return }
        controller.show(request) { url, onEnd in
            WebAuthenticationLoginSession.start(url: url, window: window, onEnd: onEnd)
        }
    }
}
#endif
