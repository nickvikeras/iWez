import Foundation

// Swift-side mirrors of the iwez-core UniFFI records (DESIGN §4.8). The app's bridge maps each
// UniFFI value to the matching one of these (`PanePalette` leaves out the core record's pane id,
// which `HostEvent.palette` carries), so this module never imports the generated bindings.

/// A pane's identity across the app: the host record's id plus the server's `pane_id` (§7.1).
public struct PaneRef: Hashable, Codable, Sendable, CustomStringConvertible {
    public var host: UUID
    public var pane: UInt64

    public init(host: UUID, pane: UInt64) {
        self.host = host
        self.pane = pane
    }

    public var description: String { "\(host.uuidString)/\(pane)" }
}

/// Level of detail of a pane subscription (§4.4).
public enum Lod: Sendable, Hashable, Codable {
    case full
    case thumb
}

public struct MuxPane: Sendable, Hashable, Codable {
    public var paneID: UInt64
    public var title: String
    public var cwd: String?
    public var cols: UInt16
    public var rows: UInt16
    public var left: UInt16
    public var top: UInt16
    public var isActive: Bool
    public var isZoomed: Bool

    public init(
        paneID: UInt64, title: String, cwd: String?, cols: UInt16, rows: UInt16,
        left: UInt16, top: UInt16, isActive: Bool, isZoomed: Bool
    ) {
        self.paneID = paneID
        self.title = title
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
        self.left = left
        self.top = top
        self.isActive = isActive
        self.isZoomed = isZoomed
    }
}

/// A tab as the mux reports it; `tabs` arrays keep the desktop's tab order.
public struct MuxTab: Sendable, Hashable, Codable {
    public var tabID: UInt64
    public var windowID: UInt64
    public var title: String
    public var panes: [MuxPane]

    public init(tabID: UInt64, windowID: UInt64, title: String, panes: [MuxPane]) {
        self.tabID = tabID
        self.windowID = windowID
        self.title = title
        self.panes = panes
    }
}

/// A workspace with its raw name; `Names` maps it for display (§7.1).
public struct MuxWorkspace: Sendable, Hashable, Codable {
    public var name: String
    public var tabs: [MuxTab]

    public init(name: String, tabs: [MuxTab]) {
        self.name = name
        self.tabs = tabs
    }
}

/// A pane's palette as 0xRRGGBB values; `colors` has 256 entries.
public struct PanePalette: Sendable, Hashable, Codable {
    public var fg: UInt32
    public var bg: UInt32
    public var cursorFg: UInt32
    public var cursorBg: UInt32
    public var cursorBorder: UInt32
    public var selectionFg: UInt32
    public var selectionBg: UInt32
    public var colors: [UInt32]

    public init(
        fg: UInt32, bg: UInt32, cursorFg: UInt32, cursorBg: UInt32, cursorBorder: UInt32,
        selectionFg: UInt32, selectionBg: UInt32, colors: [UInt32]
    ) {
        self.fg = fg
        self.bg = bg
        self.cursorFg = cursorFg
        self.cursorBg = cursorBg
        self.cursorBorder = cursorBorder
        self.selectionFg = selectionFg
        self.selectionBg = selectionBg
        self.colors = colors
    }
}

/// OSC 9;4 progress of a pane (§4.7).
public enum PaneProgress: Sendable, Hashable {
    case none
    case percent(UInt8)
    case error(UInt8)
    case indeterminate
}

/// The core's per-pane mark snapshot (§4.7). A snapshot with every field clear means "no marks".
public struct PaneActivity: Sendable, Hashable {
    public var pane: UInt64
    public var bell: Bool
    public var notification: String?
    public var progress: PaneProgress
    public var newOutput: Bool

    public init(pane: UInt64, bell: Bool, notification: String?, progress: PaneProgress, newOutput: Bool) {
        self.pane = pane
        self.bell = bell
        self.notification = notification
        self.progress = progress
        self.newOutput = newOutput
    }

    public var hasMarks: Bool { bell || notification != nil || progress != .none || newOutput }
}

public enum AlertKind: Sendable, Hashable {
    case bell
    case notification(title: String?, body: String)
    case progress(PaneProgress)
}

public struct PaneAlert: Sendable, Hashable {
    public var pane: UInt64
    public var tsMs: UInt64
    public var kind: AlertKind

    public init(pane: UInt64, tsMs: UInt64, kind: AlertKind) {
        self.pane = pane
        self.tsMs = tsMs
        self.kind = kind
    }
}

/// One entry of a pane's hyperlink side table (§5).
public struct PaneLink: Sendable, Hashable {
    public var id: UInt16
    public var url: String

    public init(id: UInt16, url: String) {
        self.id = id
        self.url = url
    }
}

/// A pane asked this device to open `url` (§4.9): its `open_url` user var named this device's
/// `SetClientId` hostname exactly. The core passes only `https://` URLs with no whitespace or
/// control character.
public struct OpenURLRequest: Sendable, Hashable {
    public var pane: UInt64
    public var tsMs: UInt64
    public var url: String
    /// The loopback ports on the host that the program that asked waits on for the login's
    /// callback: the ports the user var listed, or else the URL's loopback `redirect_uri` port.
    /// Empty: nothing to forward.
    public var callbackPorts: [UInt16]

    public init(pane: UInt64, tsMs: UInt64, url: String, callbackPorts: [UInt16]) {
        self.pane = pane
        self.tsMs = tsMs
        self.url = url
        self.callbackPorts = callbackPorts
    }
}

public struct IngestPane: Sendable, Hashable {
    public var pane: UInt64
    public var bytesPerS: Double

    public init(pane: UInt64, bytesPerS: Double) {
        self.pane = pane
        self.bytesPerS = bytesPerS
    }
}

/// One ingest-meter sample (§4.5), 1 Hz while a session is live.
public struct IngestSample: Sendable, Hashable {
    public var bytesPerS: Double
    public var messagesPerS: Double
    public var tcpBytesPerS: Double
    public var topPanes: [IngestPane]

    public init(bytesPerS: Double, messagesPerS: Double, tcpBytesPerS: Double, topPanes: [IngestPane]) {
        self.bytesPerS = bytesPerS
        self.messagesPerS = messagesPerS
        self.tcpBytesPerS = tcpBytesPerS
        self.topPanes = topPanes
    }
}

/// What the core did on `resume()` / `networkChanged()` (§4.6).
public enum ResumeOutcome: Sendable, Hashable {
    case alive(rttMs: Double)
    case reconnecting(reason: String)
    case connecting
}

/// Mirrors the core's `HostState`.
public enum HostConnectionState: Sendable, Hashable {
    case connecting(attempt: UInt32, via: String)
    case live(weztermVersion: String, codec: UInt32, via: String, transport: String, connectMs: Double)
    /// `sinceUnixMs` is when this failure was reported; `HostsStore` keeps the first one of an outage.
    case offline(reason: String, sinceUnixMs: UInt64, willRetry: Bool, tailscaleDown: Bool)
    case codecMismatch(server: UInt32, client: UInt32)
    /// Trust on first use: the app may pin `offered` only to records for this `host`/`port` (§6.3).
    case hostKeyUnknown(host: String, port: UInt16, offered: String)
    case hostKeyMismatch(host: String, port: UInt16, expected: String, offered: String)
    case authFailed(reason: String)
    case closed
}

/// Result of the core's one-shot "test connection" (host setup, §7.2).
public enum TestResult: Sendable, Hashable {
    case ok(weztermVersion: String, codec: UInt32, via: String, transport: String, hostKey: String, connectMs: Double, panes: UInt32)
    case hostKeyUnknown(host: String, port: UInt16, offered: String)
    case hostKeyMismatch(host: String, port: UInt16, expected: String, offered: String)
    case codecMismatch(server: UInt32, client: UInt32)
    case failed(stage: String, reason: String)
}

/// The pixels of one image a pane's rows place (§5, §6.5), as the core sends them in answer to
/// `HostCore.requestImage(pane:id:)`.
public struct TerminalImage: Sendable, Hashable {
    /// One frame of `.rgba` content.
    public struct Frame: Sendable, Hashable {
        /// Straight (not premultiplied) sRGB RGBA8, rows top-down, `width × height × 4` bytes.
        public var rgba: Data
        /// How long the frame shows in an animation.
        public var durationMs: UInt32

        public init(rgba: Data, durationMs: UInt32) {
            self.rgba = rgba
            self.durationMs = durationMs
        }
    }

    public enum Content: Sendable, Hashable {
        /// Decoded frames: one is a still image, more an animation. No side exceeds 16384.
        case rgba(width: UInt32, height: UInt32, frames: [Frame])
        /// The image file as the program sent it (PNG, JPEG, GIF, WebP, …).
        case encoded(Data)
        /// The host no longer has the image, or it is too large.
        case unavailable(reason: String)
    }

    /// The content-derived id the rows' placements name: the same id always means the same pixels.
    public var id: UInt64
    public var content: Content

    public init(id: UInt64, content: Content) {
        self.id = id
        self.content = content
    }
}

/// Everything one host's core reports, in the core's order (§4.8). `.frame` carries PaneFrame v3
/// bytes from that pane's subscription.
public enum HostEvent: Sendable, Hashable {
    case state(HostConnectionState)
    case model(generation: UInt64, workspaces: [MuxWorkspace])
    case title(pane: UInt64, title: String)
    case activity(PaneActivity)
    case marksDropped
    case alert(PaneAlert)
    /// A pane asked this device to open a URL (§4.9).
    case openURL(OpenURLRequest)
    case palette(pane: UInt64, palette: PanePalette)
    case links(pane: UInt64, links: [PaneLink])
    case frame(pane: UInt64, bytes: Data)
    /// The answer to `HostCore.requestImage(pane:id:)`.
    case image(pane: UInt64, image: TerminalImage)
    case paneGone(pane: UInt64)
    case warning(String)
    case ingest(IngestSample)
    case resume(ResumeOutcome)
    case sshEvent(String)
    /// The reply to one `HostCore.perform` (§7.10).
    case actionResult(ActionResult)
}
