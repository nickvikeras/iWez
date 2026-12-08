import Foundation

/// Everything the core needs to reach one host (mirrors the core's `HostConfig`, §4.8, §6.3).
public struct HostConnectionConfig: Sendable, Hashable {
    public var hostID: String
    public var sshHost: String
    public var lanHost: String?
    public var port: UInt16
    public var user: String
    /// `SHA256:<base64>`; nil makes the core stop at `HostConnectionState.hostKeyUnknown`.
    public var pinnedHostKey: String?
    public var socketPath: String
    /// Absolute path of `wezterm` on the host; nil turns the exec fallback off.
    public var execWeztermPath: String?
    /// File the core appends every outgoing PDU line to (§4.3 safety proof); nil = no trace.
    public var pduTracePath: String?
    /// The `SetClientId` hostname the first input or action grant of a session sends (§4.3), for
    /// example `iWez (iPad)`; see `clientName(device:)`.
    public var clientName: String

    /// The `SetClientId` hostname used when the caller names no device.
    public static let defaultClientName = "iWez"

    /// `iWez (<device>)` (§4.3), the name `wezterm cli list-clients` shows for this app.
    public static func clientName(device: String) -> String {
        "iWez (\(device))"
    }

    public init(
        hostID: String, sshHost: String, lanHost: String?, port: UInt16, user: String,
        pinnedHostKey: String?, socketPath: String, execWeztermPath: String?, pduTracePath: String?,
        clientName: String
    ) {
        self.hostID = hostID
        self.sshHost = sshHost
        self.lanHost = lanHost
        self.port = port
        self.user = user
        self.pinnedHostKey = pinnedHostKey
        self.socketPath = socketPath
        self.execWeztermPath = execWeztermPath
        self.pduTracePath = pduTracePath
        self.clientName = clientName
    }

    public init(record: HostRecord, pduTracePath: String? = nil, clientName: String = defaultClientName) {
        self.init(
            hostID: record.id.uuidString,
            sshHost: record.sshHost,
            lanHost: record.lanHost,
            port: record.port,
            user: record.user,
            pinnedHostKey: record.pinnedHostKey,
            socketPath: record.socketPath,
            execWeztermPath: record.execWeztermPath,
            pduTracePath: pduTracePath,
            clientName: clientName
        )
    }
}

/// One host's connection in the core (`MuxHost`). Every method returns at once; the core reports
/// results through the `HostEventSink` it was created with.
public protocol HostCore: AnyObject, Sendable {
    /// Starts the connection supervisor; does nothing when it already runs.
    func connect()
    /// Foreground: ping with a short timeout, then resync or reconnect (§4.6).
    func resume()
    /// A network path change; same as `resume()` (§4.6), so after `disconnect()` it reconnects:
    /// `HostActor` forwards it only while no close was requested.
    func networkChanged()
    /// Graceful SSH disconnect; the sink receives `.state(.closed)` once the connection is closed.
    func disconnect()
    /// Frames of this subscription arrive on the host's sink as `.frame(pane:bytes:)`.
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle
    /// Clears the pane's activity marks in the core (§4.7).
    func markSeen(pane: UInt64)
    /// Asks for image `id`, which a placement in `pane`'s rows names (§5); the answer arrives on
    /// the host's sink as `.image(pane:image:)`. The core ignores a request while it fetches the
    /// same image and leaves one for an id no encoded row named unanswered, so the caller asks
    /// again (at most every 10 s) while it still needs the image.
    func requestImage(pane: UInt64, id: UInt64)

    // Input (§4.3, §6.6). Every call returns at once; `false` means nothing was queued (input is
    // not armed for that pane, or no session is live).

    /// Adds `pane` to the panes input is armed for: the core holds the session's `InputGrant`
    /// while any pane is armed, and other armed panes stay armed (§7.7: one input lock per pane,
    /// kept by `HostCommands`). Arming an armed pane changes nothing. The first grant of a session
    /// also sends `SetClientId` once. `reason` (a log token such as `hardware-key`) says why, for
    /// the app log.
    func armInput(pane: UInt64, reason: String)
    /// Disarms `pane`: its input not yet sent is discarded, and the `InputGrant` is dropped once no
    /// pane is armed. `reason` (a log token such as `terminal-unfocused`) says why, for the app log.
    func disarmInput(pane: UInt64, reason: String)
    /// Disarms every pane and drops the `InputGrant` (the scene went to the background, §6.6).
    func disarmAllInput(reason: String)
    /// Sends one input message under the armed grant; `false` unless armed for `pane`. A
    /// `.wheel` item also needs the pane to grab the mouse (§7.3).
    func send(_ item: InputItem, pane: UInt64) -> Bool
    /// Sends `items` in order under a one-shot grant that exists only for them (§6.6 key row taps,
    /// §6.6 composer Send/Insert), whether or not input is armed. `false` when no session is live
    /// or `items` holds a `.wheel` item.
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool

    /// Writes `data` as `fileName` into `directory` on the host over the host's SSH connection
    /// (§10.5 image paste) and returns where it landed.
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome

    /// §4.9 browser login: listens on the device's loopback addresses on each of `ports` and pipes
    /// each connection to `localhost` on the same port on the host over the host's SSH connection,
    /// until the handle is stopped or released, or 5 minutes pass. `events` is called on the
    /// core's threads.
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle

    /// Runs the host's places program `program` (§7.12) over the host's SSH connection and
    /// returns its output.
    func listPlaces(program: String) async -> PlacesOutcome

    /// Sends one §7.10 action message with its own `ActionGrant` and returns its id; the reply
    /// arrives on the sink as `.actionResult` with that id.
    func perform(_ action: PaneAction) -> UInt64
}

/// The result of `HostCore.upload(_:fileName:directory:)`.
public enum UploadOutcome: Sendable, Equatable {
    /// The file's absolute path on the host.
    case uploaded(path: String)
    /// Why nothing was uploaded, as the core reports it.
    case failed(message: String)
}

/// What a loopback forward reports (§4.9), mirroring the core's `LoopbackForwardEvent`.
public enum LoopbackForwardEvent: Sendable, Hashable {
    case listening(addresses: [String])
    /// It never listened (a target other than the loopback, or nothing could bind); nothing
    /// follows.
    case failed(reason: String)
    /// A forwarded request was answered (once).
    case served
    /// It stopped: `stopped`, `expired after 300 s` or `host removed`; nothing follows.
    case ended(reason: String)
}

/// One running loopback forward (`LoopbackForward`). `stop()` also runs when it is released.
public protocol LoopbackForwardHandle: AnyObject, Sendable {
    func stop()
}

/// The result of `HostCore.listPlaces(program:)`.
public enum PlacesOutcome: Sendable, Equatable {
    /// The program's stdout, in the §7.12 format if the program is right.
    case listed(output: String)
    /// Why the program did not run or failed, as the core reports it.
    case failed(message: String)
}

/// One pane subscription (`PaneSubscription`). `cancel()` also runs when the handle is released.
public protocol PaneSubscriptionHandle: AnyObject, Sendable {
    func update(lod: Lod, maxHz: Float)
    /// The reply arrives on the host's sink as a frame with the SCROLLBACK flag.
    func fetchScrollback(beforeRow: Int64, count: UInt16)
    func cancel()
}

/// Creates host connections. The app's implementation owns the device key signer and adapts the
/// UniFFI `MuxHost`, `HostObserver` and `FrameSink` to these protocols.
public protocol HostCoreFactory: Sendable {
    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore
    func testConnection(config: HostConnectionConfig) async -> TestResult
}
