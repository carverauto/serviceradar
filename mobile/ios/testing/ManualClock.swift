import ServiceRadarDashboards
import Synchronization

/// A time that passes only when the test says so.
final class ManualClock: Sendable {
    private struct Sleeper {
        let end: Duration
        let wake: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Duration.zero
        var sleepers: [Int: Sleeper] = [:]
        var names = 0
    }

    private let start = ContinuousClock.now
    private let state = Mutex(State())

    var screenTime: ScreenTime {
        ScreenTime(now: { self.start + self.now }, sleep: { try await self.sleep($0) })
    }

    var now: Duration { state.withLock { $0.now } }

    /// When the next one wakes up. Nil when nobody sleeps.
    var nextEnd: Duration? { state.withLock { $0.sleepers.values.map(\.end).min() } }

    /// Wakes up those whose time has come.
    func move(to time: Duration) {
        let awake = state.withLock { state in
            state.now = time
            let awake = state.sleepers.filter { $0.value.end <= time }
            for name in awake.keys { state.sleepers[name] = nil }
            return awake.values.map(\.wake)
        }
        for sleeper in awake { sleeper.resume() }
    }

    private func sleep(_ duration: Duration) async throws {
        let name = state.withLock { state in
            state.names += 1
            return state.names
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, any Error>) in
                state.withLock { $0.sleepers[name] = Sleeper(end: $0.now + duration, wake: wake) }
                if Task.isCancelled { cancel(name) }
            }
        } onCancel: {
            cancel(name)
        }
    }

    private func cancel(_ name: Int) {
        state.withLock { $0.sleepers.removeValue(forKey: name) }?.wake.resume(throwing: CancellationError())
    }
}
