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

    public static let system = ScreenTime(now: { .now }, sleep: { try await Task.sleep(for: $0) })
}
