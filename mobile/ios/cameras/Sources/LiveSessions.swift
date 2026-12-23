import Foundation
import ServiceRadarDashboards

/// Marks the requests that open, keep and close a session. They are sent also while the app is locked or off the
/// screen: a user who leaves at any moment must not leave a session open. The question about the budget comes before
/// each session and has no mark, so none begins then.
public enum LiveRequest {
    /// The task that gets a new token for such a request has it too.
    @TaskLocal public static var isSet = false
}

/// The live cameras of one installation: how many there are, and how to reach them.
///
/// It outlives the screens, because a session that a screen leaves behind is still to be closed.
@MainActor public final class LiveSessions {
    /// More than a phone can decode helps nobody. The budget of the server can be smaller.
    static let mostAtOnce = 4

    let api: CamerasAPI
    let connect: CameraMedia.Connect
    let time: ScreenTime
    /// The network costs money by the amount of data.
    public var isMetered = false

    private var count = 0
    private var work: [String: Task<Void, Never>] = [:]
    private var isAsking = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(api: CamerasAPI, media: CameraMedia, time: ScreenTime = .system) {
        self.api = api
        connect = media.connect
        self.time = time
    }

    /// Room for one more. To be given back when it is closed on the server.
    func take() -> Bool {
        guard count < Self.mostAtOnce else { return false }
        count += 1
        return true
    }

    func giveBack() { count -= 1 }

    /// One asks at a time how many the server allows, until it has opened its own.
    func startAsking() async {
        if isAsking { await withCheckedContinuation { waiting.append($0) } } else { isAsking = true }
    }

    func stopAsking() {
        // Goes over to the next one without a moment in between.
        if waiting.isEmpty { isAsking = false } else { waiting.removeFirst().resume() }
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
