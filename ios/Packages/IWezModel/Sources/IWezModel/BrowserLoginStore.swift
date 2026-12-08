import Foundation
import Observation

/// Browser logins that programs in panes asked this device for (§4.9): the newest request not yet
/// shown. A newer request replaces one still waiting (the program was run again); the app's login
/// controller takes it once a scene can show it.
@MainActor
@Observable
public final class BrowserLoginStore {
    public struct Request: Sendable, Hashable, Identifiable {
        public var id: UUID
        public var pane: PaneRef
        /// `https://`, as the core checked it.
        public var url: String
        /// The loopback ports on the host to forward while the login is shown; empty: none.
        public var callbackPorts: [UInt16]
        /// When the pane asked.
        public var date: Date

        public init(id: UUID = UUID(), pane: PaneRef, url: String, callbackPorts: [UInt16], date: Date) {
            self.id = id
            self.pane = pane
            self.url = url
            self.callbackPorts = callbackPorts
            self.date = date
        }
    }

    /// The request waiting to be shown.
    public private(set) var pending: Request?

    public init() {}

    /// Hands the waiting request to the caller, which shows it.
    public func take() -> Request? {
        defer { pending = nil }
        return pending
    }

    func receive(_ request: OpenURLRequest, host: UUID) {
        pending = Request(
            pane: PaneRef(host: host, pane: request.pane), url: request.url, callbackPorts: request.callbackPorts,
            date: Date(timeIntervalSince1970: TimeInterval(request.tsMs) / 1000))
    }

    func removeHosts(notIn keep: Set<UUID>) {
        if let pending, !keep.contains(pending.pane.host) { self.pending = nil }
    }
}
