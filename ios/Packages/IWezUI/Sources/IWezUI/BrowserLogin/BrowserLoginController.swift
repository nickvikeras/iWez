import Foundation
import IWezModel

/// One login sheet on screen (§4.9): `ASWebAuthenticationSession` in the app, a fake in tests.
@MainActor
public protocol BrowserLoginSession: AnyObject {
    /// Closes the sheet. The session's end callback may still follow; the controller ignores it.
    func cancel()
}

/// Shows the browser logins that programs in panes ask this device for (§4.9), one at a time.
///
/// For a request with callback ports, the host's loopback forward of those ports runs exactly as
/// long as the login's sheet: it starts with the sheet and stops when the sheet closes, however it
/// closes. The sheet closes itself once the forward reports the callback served (the program on
/// the host got its callback), and when the forward ends on its own (5 minutes, or the host went
/// away): the login can no longer finish then. A forward that never listens leaves the sheet open,
/// as the desktop opens the URL even when its forward fails. A newer request that is shown
/// replaces the login on screen; a request older than `staleAfter` is dropped, since its program
/// stopped waiting, and leaves the login on screen alone, as does one with no usable URL.
@MainActor
public final class BrowserLoginController {
    /// Starts a sheet for `url`; calls `onEnd` once when the sheet goes away. Nil: it could not
    /// start.
    public typealias StartSession = @MainActor (
        _ url: URL, _ onEnd: @escaping @MainActor () -> Void
    ) -> (any BrowserLoginSession)?
    /// Starts the loopback forward of `ports` on `pane`'s host; nil when that host has no core.
    public typealias StartForward = @MainActor (
        _ pane: PaneRef, _ ports: [UInt16], _ events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> (any LoopbackForwardHandle)?

    /// The desktop's forward lives 5 minutes, and a CLI's OAuth login waits about as long.
    public static let staleAfter: TimeInterval = 300

    private struct Login {
        let id: UUID
        let request: BrowserLoginStore.Request
        let session: any BrowserLoginSession
        let forward: (any LoopbackForwardHandle)?
    }

    private let startForward: StartForward
    private let log: @MainActor (String) -> Void
    private let now: @MainActor () -> Date
    private var current: Login?

    public init(
        startForward: @escaping StartForward, log: @escaping @MainActor (String) -> Void,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.startForward = startForward
        self.log = log
        self.now = now
    }

    /// The request of the login on screen.
    public var shown: BrowserLoginStore.Request? { current?.request }

    /// Shows `request`'s URL in a sheet from `startSession`, closing the login on screen first. A
    /// stale request, or one with no https URL, is dropped and changes nothing.
    public func show(_ request: BrowserLoginStore.Request, startSession: StartSession) {
        let urlHost = URL(string: request.url)?.host() ?? "-"
        let fields = "host=\(request.pane.host.uuidString) pane=\(request.pane.pane) url_host=\(urlHost)"
            + " ports=\(request.callbackPorts.isEmpty ? "-" : request.callbackPorts.map(String.init).joined(separator: ","))"
        guard now().timeIntervalSince(request.date) < Self.staleAfter else {
            log("browser-login dropped \(fields) reason=stale")
            return
        }
        guard let url = URL(string: request.url), url.scheme == "https", url.host() != nil else {
            log("browser-login dropped \(fields) reason=not-an-https-url")
            return
        }
        if let current { end(current, reason: "replaced") }
        let id = UUID()
        var forward: (any LoopbackForwardHandle)?
        if !request.callbackPorts.isEmpty {
            forward = startForward(request.pane, request.callbackPorts) { [weak self] event in
                Task { @MainActor in self?.forwardEvent(event, login: id) }
            }
            if forward == nil { log("browser-login no-forward \(fields) reason=host-not-running") }
        }
        guard let session = startSession(url, { [weak self] in self?.sessionEnded(login: id) }) else {
            forward?.stop()
            log("browser-login failed \(fields) reason=sheet-did-not-start")
            return
        }
        current = Login(id: id, request: request, session: session, forward: forward)
        log("browser-login shown \(fields)")
    }

    private func forwardEvent(_ event: LoopbackForwardEvent, login id: UUID) {
        guard let current, current.id == id else { return }
        switch event {
        case let .listening(addresses):
            log("browser-login forward listening=\(addresses.joined(separator: ","))")
        case let .failed(reason):
            log("browser-login forward failed reason=\(reason)")
        case .served:
            end(current, reason: "served")
        case let .ended(reason):
            end(current, reason: "forward-ended (\(reason))")
        }
    }

    private func sessionEnded(login id: UUID) {
        guard let current, current.id == id else { return }
        end(current, reason: "closed")
    }

    private func end(_ login: Login, reason: String) {
        current = nil
        login.forward?.stop()
        login.session.cancel()
        log("browser-login ended pane=\(login.request.pane.pane) reason=\(reason)")
    }
}
