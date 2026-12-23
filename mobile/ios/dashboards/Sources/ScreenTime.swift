/// The time for work that repeats while a screen is open. It also passes while the device sleeps.
public struct ScreenTime: Sendable {
    public let now: @Sendable () -> ContinuousClock.Instant
    public let sleep: @Sendable (Duration) async throws -> Void

    public init(
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// Waits for the work, but not longer than this. The work goes on then, and also when the calling task is cancelled.
    @MainActor public func wait(atMost limit: Duration, for work: @escaping @MainActor () async -> Void) async {
        await Task {
            let (done, end) = AsyncStream<Void>.makeStream()
            let limit = Task {
                try? await sleep(limit)
                end.finish()
            }
            Task {
                await work()
                end.finish()
            }
            for await _ in done {}
            limit.cancel()
        }.value
    }

    public static let system = ScreenTime(now: { .now }, sleep: { try await Task.sleep(for: $0) })
}
