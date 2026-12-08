import Testing
@testable import IWezInput

/// A sleep the test ends by hand, cancelled as `Task.sleep` is: it throws when its task is already
/// cancelled as it starts, but once started it resumes normally, as `Task.sleep` does when the
/// cancel lands after its timer fired.
@MainActor
private final class ManualSleep {
    private var sleeper: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func sleep() async throws {
        try Task.checkCancellation()
        await withCheckedContinuation { continuation in
            sleeper = continuation
            waiter?.resume()
            waiter = nil
        }
    }

    /// Returns once the repeater is asleep.
    func untilAsleep() async {
        if sleeper != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func wake() {
        let continuation = sleeper
        sleeper = nil
        continuation?.resume()
    }
}

@MainActor
@Suite struct KeyRepeaterTests {
    @Test func repeatsUntilStoppedAndNotOnceMoreWhenTheSleepHadAlreadyEnded() async {
        let clock = ManualSleep()
        let repeater = KeyRepeater(sleep: { _ in try await clock.sleep() })
        var sent = 0
        repeater.start(delay: .milliseconds(400), interval: .milliseconds(50)) { sent += 1 }

        await clock.untilAsleep()
        clock.wake()
        await clock.untilAsleep()
        clock.wake()
        await clock.untilAsleep()
        #expect(sent == 2)

        // The key is released while the woken repeat waits for the main actor.
        let task = repeater.task
        repeater.stop()
        clock.wake()
        await task?.value
        #expect(sent == 2)
    }
}
