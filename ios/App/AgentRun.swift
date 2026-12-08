import Foundation
import IWezModel
import IWezRender
import IWezUI
import UIKit

/// The app's agent-run hooks: the scripted exercises (`-iwez.exercise m1|m2|m3`, DESIGN §10.4,
/// §10.5, §10.6; m2 and m3 also read `-iwez.exercisePanes`) and the renderer benchmark (`-iwez.benchmark
/// render`, §12.3 on-device frame times of the §6.5 Metal renderer; its `benchmark render` lines
/// carry `renderer=metal`, `cpu_p95_ms=` and `cold_p95_ms=`). Each does nothing unless its launch
/// option is set, and `LaunchOptions` keeps those options only in builds that allow agent-run
/// options (Debug and Profile).
@MainActor
enum AgentRun {
    /// This app build: `debug`, `profile` (Release optimizations with agent-run options) or
    /// `release`.
    static var appBuild: String {
        #if DEBUG
        "debug"
        #elseif IWEZ_AGENT_RUN
        "profile"
        #else
        "release"
        #endif
    }

    /// What the root needs to run the `exercise` launch option; nil when it is not set.
    static func exerciseContext(for app: RunningApp) -> ExerciseContext? {
        guard app.launchOptions.exercise != nil else { return nil }
        return ExerciseContext(
            agentRunOptionsAllowed: AppComposition.agentRunOptionsAllowed,
            documentsDirectory: AppFiles.documents,
            pauseTimeout: app.launchOptions.exercisePauseMs.map { .milliseconds($0) },
            log: { AppLog.shared.event($0) }
        )
    }

    private static var benchmarkStarted = false

    /// `-iwez.benchmark render`, once per process, when a window is up: `RendererBenchmark.fullRedraw`
    /// (160×55, 200 iterations) at 12 pt and at the font size that fits 160 columns across this
    /// screen, then `ScrollHitchProbe` for 10 s in the key window at that fit-width size. Logs a
    /// `benchmark env` line (device model, OS, builds, screen), the benchmark's own `benchmark
    /// render …` lines verbatim, then `benchmark done`. The app starts no host connection in a
    /// benchmark run (`AppComposition`).
    static func runBenchmarkIfRequested(_ app: RunningApp) async {
        guard let name = app.launchOptions.benchmark, !benchmarkStarted else { return }
        benchmarkStarted = true
        let log = AppLog.shared
        guard name == "render" else {
            log.event("benchmark refused reason=unknown-name name=\(AppLog.token(name))")
            return
        }
        guard let window = await foregroundKeyWindow(), let scene = window.windowScene else {
            log.event("benchmark failed reason=no-window")
            return
        }
        // Launch work (the first layout, the snapshot restore) settles before the timings.
        try? await Task.sleep(for: .seconds(2))
        let screen = scene.screen
        let width = screen.bounds.width
        let scale = screen.scale
        let fitWidth = CellMetrics.fontSize(fittingColumns: ScrollHitchProbe.columns, width: width, scale: scale)
        log.event(
            "benchmark env model=\(AppLog.token(DeviceIdentity.modelIdentifier)) device=\(AppLog.token(UIDevice.current.model))"
                + " os=\(AppLog.token(UIDevice.current.systemName))-\(AppLog.token(UIDevice.current.systemVersion))"
                + " simulator=\(isSimulator ? "yes" : "no") build=\(RendererBenchmark.buildConfiguration) app_build=\(appBuild)"
                + " screen_pt=\(Int(width))x\(Int(screen.bounds.height)) scale=\(scale)"
                + " fps_max=\(screen.maximumFramesPerSecond) fit_width_pt=\(String(format: "%.3f", Double(fitWidth)))"
        )
        for fontSize in [12, fitWidth] {
            _ = await RendererBenchmark.fullRedraw(iterations: 200, fontSize: fontSize, scale: scale) { log.event($0) }
        }
        _ = await ScrollHitchProbe(hostView: window, fontSize: fitWidth).run(seconds: 10) { log.event($0) }
        log.event("benchmark done")
    }

    /// The key window of a foreground-active scene, waiting up to 30 s for one.
    private static func foregroundKeyWindow() async -> UIWindow? {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let window = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }?
                .keyWindow
            if let window { return window }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }
}
