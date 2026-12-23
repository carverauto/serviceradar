import Foundation
import ServiceRadarDashboards

/// Marks the requests that open and close a session. They are sent also while the app is locked or off the screen: a
/// user who leaves at any moment must not leave a session open. `LiveSessions` lets none begin then.
public enum LiveRequest {
    /// The task that gets a new token for such a request has it too.
    @TaskLocal public static var isSet = false
}

/// The live cameras of one installation: how many there are, and how to reach them.
///
/// It outlives the screens, because a session that a screen leaves behind is still to be closed.
@MainActor public final class LiveSessions {
    /// More than a phone can decode helps nobody.
    static let mostAtOnce = 4
    /// The most by which a pause gets longer or shorter.
    private static let mostSpread = 0.3

    let api: CamerasAPI
    let connect: CameraMedia.Connect
    let time: ScreenTime
    /// Waits as long as no session may begin.
    private let allowed: @MainActor () async -> Void
    private let random: @Sendable () -> Double
    /// The network costs money by the amount of data.
    public var isMetered = false

    private var count = 0
    private var work: [String: Task<Void, Never>] = [:]
    /// Those that wait for room, from the first one.
    private var waiting: [(name: Int, turn: CheckedContinuation<Bool, Never>)] = []
    private var names = 0

    /// `allowed` returns when a session may begin. `random` gives numbers between -1 and 1, which spread the pauses.
    public init(
        api: CamerasAPI, media: CameraMedia, time: ScreenTime = .system,
        allowed: @escaping @MainActor () async -> Void = {},
        random: @escaping @Sendable () -> Double = { .random(in: -1...1) }
    ) {
        self.api = api
        connect = media.connect
        self.time = time
        self.allowed = allowed
        self.random = random
    }

    /// Longer or shorter, so that many phones that lost one server do not come back in the same moment. What a busy
    /// server asked for only gets longer.
    func spread(_ pause: Duration, asked: Duration = .zero) -> Duration {
        let part = Self.mostSpread * random()
        return max(pause * (1 + part), asked * (1 + abs(part)))
    }

    /// Returns when a session may begin, or when the calling task is cancelled.
    func untilAllowed() async {
        let (done, end) = AsyncStream<Void>.makeStream()
        Task {
            await allowed()
            end.finish()
        }
        for await _ in done {}
    }

    /// Waits for room for one more, which is to be given back when it is closed on the server. False when the calling
    /// task is cancelled.
    func take() async -> Bool {
        if Task.isCancelled { return false }
        guard count == Self.mostAtOnce else {
            count += 1
            return true
        }
        names += 1
        let name = names
        let hasRoom = await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                if Task.isCancelled { turn.resume(returning: false) } else { waiting.append((name, turn)) }
            }
        } onCancel: {
            Task { @MainActor in stopWaiting(name) }
        }
        guard hasRoom, Task.isCancelled else { return hasRoom }
        giveBack()
        return false
    }

    /// The room goes over to the next one without a moment in between.
    func giveBack() {
        if waiting.isEmpty { count -= 1 } else { waiting.removeFirst().turn.resume(returning: true) }
    }

    private func stopWaiting(_ name: Int) {
        guard let place = waiting.firstIndex(where: { $0.name == name }) else { return }
        waiting.remove(at: place).turn.resume(returning: false)
    }

    /// Starts when everything before for the same camera has ended: the server gives one relay to all viewers of a
    /// camera, so closing the old one could end the new one.
    func run(_ camera: String, _ steps: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let before = work[camera]
        let task = Task {
            await before?.value
            if !Task.isCancelled { await steps() }
        }
        work[camera] = task
        return task
    }

    /// Waits until every session is closed. Those that a screen still shows do not end by themselves.
    public func ended() async {
        for task in work.values { await task.value }
    }

    /// Waits for `ended`, but not longer than a user would. What is left ends with its lease.
    public func endedSoon() async {
        let time = time
        // A task of its own, because the one that calls may be cancelled.
        await Task {
            let (done, end) = AsyncStream<Void>.makeStream()
            let limit = Task {
                try? await time.sleep(.seconds(5))
                end.finish()
            }
            Task {
                await ended()
                end.finish()
            }
            for await _ in done {}
            limit.cancel()
        }.value
    }
}
