import IWezUI
import SwiftUI
import UIKit

@main
struct IWezApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            AppRootView(composition: AppComposition.shared)
        }
        // The §7.6 shortcuts, in the iPadOS menu bar and the Cmd-hold overlay.
        .commands { IWezCommands() }
        // One window per workspace (§7.7), opened by "Open in New Window" (`WorkspaceWindows`).
        // SwiftUI keeps each window's request with its scene, so a restored window opens on its
        // workspace again; every scene shares `AppComposition.shared` (one connection per host).
        WindowGroup(for: WorkspaceWindowRequest.self) { $request in
            AppRootView(composition: AppComposition.shared, window: request)
        }
    }
}

/// Builds the composition at launch and gives every scene the scene delegate that reports
/// background and foreground transitions (DESIGN §4.6, §6.4). Agent runs log each change of the
/// §7.3 bottom-edge deferral the window roots report (`SystemGestureDeferral`).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        _ = AppComposition.shared
        if AppComposition.agentRunOptionsAllowed {
            SystemGestureDeferral.diagnostics = { line in AppLog.shared.event(line) }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

/// Forwards each scene's background and foreground transitions to the lifecycle controller, which
/// acts on the last scene leaving the foreground and the first one returning.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func sceneDidEnterBackground(_ scene: UIScene) {
        AppComposition.shared.lifecycle?.sceneDidEnterBackground()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        AppComposition.shared.lifecycle?.sceneWillEnterForeground()
    }
}

/// One scene's content: the IWezUI root over the shared directory, or why the app cannot start.
/// `window` is the workspace a workspace window was opened for, nil for the default window; the
/// agent-run exercise and benchmark run in the default window only.
struct AppRootView: View {
    let composition: AppComposition
    var window: WorkspaceWindowRequest?

    var body: some View {
        switch composition.startup {
        case let .running(app):
            IWezRootView(
                directory: app.directory,
                deviceKey: app.deviceKey,
                appInfo: app.appInfo,
                launchOptions: app.launchOptions,
                snapshots: app.snapshots,
                appLock: app.appLock,
                inputSettings: app.inputSettings,
                composerDrafts: app.composerDrafts,
                browserLogins: app.browserLogins,
                exercise: window == nil ? AgentRun.exerciseContext(for: app) : nil,
                window: window
            )
            .task {
                if window == nil { await AgentRun.runBenchmarkIfRequested(app) }
            }
        case let .failed(message):
            StartupFailureView(message: message)
        }
    }
}

struct StartupFailureView: View {
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("iWez cannot start", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
                .textSelection(.enabled)
        }
    }
}
