import Foundation
import IWezModel

/// A window for one workspace (DESIGN §7.7 multi-window, `ux.md` §5): the scene value of the app's
/// `WindowGroup(for: WorkspaceWindowRequest.self)`. SwiftUI keeps it with the scene, so a restored
/// window opens on its workspace again.
public struct WorkspaceWindowRequest: Codable, Hashable, Sendable {
    /// The host record's id.
    public var host: UUID
    /// The workspace's raw name on the host (§7.1: the name before the prefix is dropped).
    public var workspace: String

    public init(host: UUID, workspace: String) {
        self.host = host
        self.workspace = workspace
    }

    public init(_ workspace: ShownWorkspace) {
        self.init(host: workspace.host, workspace: workspace.rawName)
    }

    var workspaceRef: WorkspaceRef { WorkspaceRef(host: host, rawName: workspace) }

    /// The pane a window for the workspace opens on: its most recently viewed pane (`recent`,
    /// newest first), else its first pane in the tab-major order (§7.3).
    @MainActor
    static func entryPane(in workspace: ShownWorkspace, recent: [PaneRef]) -> PaneRef? {
        ActionController.recentPane(in: workspace, recent: recent) ?? PaneSequence(workspace: workspace).panes.first
    }
}

/// Opens workspace windows, one per workspace (§7.7), from anywhere in the app: a Board row's or
/// a tab chip's "Open in New Window", or an agent-run exercise.
///
/// Every scene's root (`IWezRootView`) registers with ``registry`` and hands it SwiftUI's
/// `openWindow` action (the most recent active scene's), so this works from code that is not a
/// view. A window already open for the workspace comes forward (`UIApplication
/// .activateSceneSession(for:)`) instead of a second one opening.
@MainActor
public enum WorkspaceWindows {
    static let registry = WorkspaceWindowRegistry()

    /// Brings the workspace's window forward, or opens one.
    public static func open(_ request: WorkspaceWindowRequest) {
        registry.open(request)
    }

    /// As ``open(_:)``, and shows `pane` there (a tab chip's "Open in New Window").
    static func open(_ request: WorkspaceWindowRequest, showing pane: PaneRef?) {
        registry.open(request, showing: pane)
    }
}

/// The app's scenes and which workspace window each is (§7.7: one window per workspace).
///
/// A workspace's window is the scene opened for it (its `WindowGroup(for:)` value), whatever it
/// shows at the moment: any window can navigate anywhere. This is the rule SwiftUI's own
/// `openWindow(value:)` applies to a value that already has a window.
@MainActor
final class WorkspaceWindowRegistry {
    /// One scene's part.
    struct Scene {
        /// The request the scene was opened for; nil for the app's default window.
        var request: WorkspaceWindowRequest?
        /// Brings the scene forward; false when the scene is gone.
        var activate: @MainActor () -> Bool
        /// Shows the workspace the scene was opened for: `pane`, or with nil its entry pane unless
        /// the scene shows that workspace already.
        var show: @MainActor (PaneRef?) -> Void
    }

    enum Outcome: Equatable {
        /// The workspace's window came forward.
        case activated(UUID)
        /// A new window was asked for.
        case opened
        /// No scene has handed over an `openWindow` action yet.
        case unavailable
    }

    private var scenes: [UUID: Scene] = [:]
    /// Scene ids in registration order, so the oldest window of a workspace wins.
    private var order: [UUID] = []
    /// A pane a new window of the request shows first (`open(_:showing:)`).
    private var pendingPanes: [WorkspaceWindowRequest: PaneRef] = [:]
    /// Opens a new window for the request: SwiftUI's `openWindow(value:)`.
    var openNewWindow: (@MainActor (WorkspaceWindowRequest) -> Void)?

    func register(_ id: UUID, _ scene: Scene) {
        if scenes[id] == nil { order.append(id) }
        scenes[id] = scene
    }

    func remove(_ id: UUID) {
        scenes[id] = nil
        order.removeAll { $0 == id }
    }

    /// The pane `open(_:showing:)` asked a new window of `request` to show, once.
    func takePendingPane(for request: WorkspaceWindowRequest) -> PaneRef? {
        pendingPanes.removeValue(forKey: request)
    }

    /// Brings the window opened for `request` forward and shows `pane` (or the workspace) there;
    /// without one, opens a new window that shows `pane` first. A scene that is gone is dropped.
    @discardableResult
    func open(_ request: WorkspaceWindowRequest, showing pane: PaneRef? = nil) -> Outcome {
        for id in order {
            guard let scene = scenes[id], scene.request == request else { continue }
            guard scene.activate() else {
                remove(id)
                continue
            }
            scene.show(pane)
            return .activated(id)
        }
        guard let openNewWindow else { return .unavailable }
        pendingPanes[request] = pane
        openNewWindow(request)
        return .opened
    }
}

#if canImport(UIKit)
import SwiftUI
import UIKit

/// The window scene a view is in, for bringing that scene forward (`WorkspaceWindows`).
@MainActor
final class WindowSceneBox {
    weak var scene: UIWindowScene?

    /// Asks the system to bring the scene forward; false when it is gone.
    func activate() -> Bool {
        guard let scene, scene.activationState != .unattached else { return false }
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: scene.session))
        return true
    }
}

/// Reports the window scene of the view it sits behind.
struct WindowSceneReader: UIViewRepresentable {
    let box: WindowSceneBox

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.box = box
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.box = box
        box.scene = view.window?.windowScene ?? box.scene
    }

    final class ReaderView: UIView {
        var box: WindowSceneBox?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { box?.scene = scene }
        }
    }
}

/// "Open in New Window" (§7.7) for a context menu, where the device has windows (not on iPhone).
struct OpenInNewWindowButton: View {
    let request: WorkspaceWindowRequest
    var pane: PaneRef?

    var body: some View {
        if UIApplication.shared.supportsMultipleScenes {
            Section {
                Button {
                    WorkspaceWindows.open(request, showing: pane)
                } label: {
                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                }
            }
        }
    }
}
#endif
