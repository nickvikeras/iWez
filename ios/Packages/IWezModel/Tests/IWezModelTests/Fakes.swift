import Foundation
import Synchronization
@testable import IWezModel

/// Records every call the model makes into the core. Input calls return `!refusesInput`; refused
/// sends are not recorded. `perform` returns ids 1, 2, 3, … like the core; `upload` succeeds at
/// `<directory>/<fileName>`; `listPlaces` answers `placesOutcome`.
final class FakeCore: HostCore {
    let calls = Mutex<[String]>([])
    let config: HostConnectionConfig
    let sink: HostEventSink
    private let refusal = Mutex(false)
    private let lastActionID = Mutex<UInt64>(0)
    private let places = Mutex(PlacesOutcome.listed(output: #"{"version":1,"places":[]}"#))

    init(config: HostConnectionConfig, sink: HostEventSink) {
        self.config = config
        self.sink = sink
    }

    var log: [String] { calls.withLock { $0 } }

    var refusesInput: Bool {
        get { refusal.withLock { $0 } }
        set { refusal.withLock { $0 = newValue } }
    }

    var placesOutcome: PlacesOutcome {
        get { places.withLock { $0 } }
        set { places.withLock { $0 = newValue } }
    }

    func clearLog() { calls.withLock { $0.removeAll() } }

    private func record(_ call: String) { calls.withLock { $0.append(call) } }

    func connect() { record("connect") }
    func resume() { record("resume") }
    func networkChanged() { record("networkChanged") }
    func disconnect() {
        record("disconnect")
        sink.yield(.state(.closed))
    }
    func markSeen(pane: UInt64) { record("markSeen \(pane)") }
    func requestImage(pane: UInt64, id: UInt64) { record("requestImage \(pane) \(id)") }

    func armInput(pane: UInt64, reason: String) { record("arm \(pane)") }
    func disarmInput(pane: UInt64, reason: String) { record("disarm \(pane) \(reason)") }
    func disarmAllInput(reason: String) { record("disarmAll \(reason)") }

    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome {
        record("upload \(data.count) \(fileName) \(directory)")
        return .uploaded(path: "\(directory)/\(fileName)")
    }

    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle {
        let label = ports.map(String.init).joined(separator: ",")
        record("forward \(label)")
        return NoForward()
    }

    final class NoForward: LoopbackForwardHandle {
        func stop() {}
    }

    func listPlaces(program: String) async -> PlacesOutcome {
        record("listPlaces \(program)")
        return placesOutcome
    }

    func send(_ item: InputItem, pane: UInt64) -> Bool {
        guard !refusesInput else { return false }
        record("send \(pane) \(item)")
        return true
    }

    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool {
        guard !refusesInput else { return false }
        record("sendOnce \(pane) \(items)")
        return true
    }

    func perform(_ action: PaneAction) -> UInt64 {
        record("perform \(action)")
        return lastActionID.withLock { id in
            id += 1
            return id
        }
    }

    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle {
        record("subscribe \(pane) \(lod) \(maxHz)")
        return FakeSubscription(pane: pane, core: self)
    }

    final class FakeSubscription: PaneSubscriptionHandle {
        let pane: UInt64
        let core: FakeCore

        init(pane: UInt64, core: FakeCore) {
            self.pane = pane
            self.core = core
        }

        func update(lod: Lod, maxHz: Float) { core.record("update \(pane) \(lod) \(maxHz)") }
        func fetchScrollback(beforeRow: Int64, count: UInt16) { core.record("scrollback \(pane) \(beforeRow) \(count)") }
        func cancel() { core.record("cancel \(pane)") }
    }
}

final class FakeFactory: HostCoreFactory {
    let made = Mutex<[FakeCore]>([])

    var core: FakeCore { made.withLock { $0.last! } }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = FakeCore(config: config, sink: events)
        made.withLock { $0.append(core) }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        .failed(stage: "fake", reason: "not connected")
    }
}

enum Fixture {
    static let host = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!

    static func record(id: UUID = host, prefix: String? = "devhost:") -> HostRecord {
        HostRecord(
            id: id, alias: "devhost", sshHost: "devhost.example.ts.net", lanHost: "devhost", user: "alice",
            socketPath: "/run/user/1000/wezterm/sock", workspacePrefix: prefix
        )
    }

    static func pane(_ id: UInt64, title: String = "", cwd: String? = nil, left: UInt16 = 0, top: UInt16 = 0, active: Bool = false) -> MuxPane {
        MuxPane(paneID: id, title: title.isEmpty ? "pane \(id)" : title, cwd: cwd, cols: 80, rows: 24, left: left, top: top, isActive: active, isZoomed: false)
    }

    static func tab(_ id: UInt64, title: String = "", _ panes: [MuxPane]) -> MuxTab {
        MuxTab(tabID: id, windowID: 1, title: title, panes: panes)
    }

    /// Workspace `devhost:iWez`: tab 10 = [1], tab 11 = [2 (left), 3 (right)], tab 12 = [4].
    static let workspaces: [MuxWorkspace] = [
        MuxWorkspace(name: "devhost:iWez", tabs: [
            tab(10, [pane(1, active: true)]),
            tab(11, [pane(3, left: 150), pane(2, active: true)]),
            tab(12, [pane(4, active: true)]),
        ]),
        MuxWorkspace(name: "default", tabs: [tab(20, [pane(5, active: true)])]),
    ]

    /// A PaneFrame v3 header prefix long enough to carry `flags` at byte 12, tagged with `seq`.
    static func frame(pane: UInt64, seq: UInt32, flags: UInt8) -> Data {
        var data = Data()
        withUnsafeBytes(of: pane.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: seq.littleEndian) { data.append(contentsOf: $0) }
        data.append(flags)
        data.append(contentsOf: [0, 0, 0, 0])
        return data
    }

    static let palette = PanePalette(
        fg: 0xFFFFFF, bg: 0, cursorFg: 0, cursorBg: 0xFFFFFF, cursorBorder: 0xFFFFFF,
        selectionFg: 0, selectionBg: 0x444444, colors: Array(repeating: 0x123456, count: 256)
    )
}

extension PaneFeedEvent {
    /// Short form for readable test failures: `palette bg=0`, `links 1`, `frame 3 flags=1`,
    /// `image 9`, `gone`.
    var brief: String {
        switch self {
        case let .palette(palette): "palette bg=\(palette.bg)"
        case let .links(links): "links \(links.map(\.id))"
        case let .frame(bytes):
            "frame \(bytes.dropFirst(8).prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) flags=\(FrameHeader.flags(bytes))"
        case let .image(image): "image \(image.id)"
        case .gone: "gone"
        }
    }
}

func briefs(_ events: [PaneFeedEvent]) -> [String] { events.map(\.brief) }
