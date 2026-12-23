import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// What a section of a screen shows.
public enum PartState<Value: Equatable & Sendable>: Equatable, Sendable {
    case loading
    /// The failure is about a later request, which brought nothing newer.
    case shown(Value, failure: APIError? = nil)
    case empty
    case failed(APIError)
}

/// A section that loads by itself, and only when the user gets to see it.
///
/// A request goes on when the caller that waits for it is cancelled.
@MainActor @Observable
public final class Part<Value: Equatable & Sendable> {
    /// Returns nil when there is nothing.
    public typealias Load = @Sendable () async throws(APIError) -> Value?

    public private(set) var state = PartState<Value>.loading

    @ObservationIgnored private var load: Load
    @ObservationIgnored private let time: ScreenTime
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var askedAt: ContinuousClock.Instant?

    public init(time: ScreenTime = .system, _ load: @escaping Load) {
        self.time = time
        self.load = load
    }

    /// Nobody has asked for it yet.
    public var isAsked: Bool { askedAt != nil }

    public var value: Value? { if case .shown(let value, _) = state { value } else { nil } }

    /// Why the last request failed.
    public var failure: APIError? {
        switch state {
        case .failed(let error), .shown(_, let error?): error
        default: nil
        }
    }

    /// Loads it the first time.
    public func show() {
        if askedAt == nil { ask() }
    }

    /// The same, and waits for the answer.
    public func loaded() async -> Value? {
        show()
        await request?.value
        return value
    }

    /// Loads it again when it was shown and is a minute old, or later when the server asked for a pause.
    public func refreshIfDue() {
        if let askedAt, time.now() >= askedAt + refreshPause(after: failure) { ask() }
    }

    /// Loads it again when it was shown. What is here stays until the answer comes.
    public func refresh() async {
        guard askedAt != nil else { return }
        ask()
        await request?.value
    }

    public func retry() { ask() }

    /// What is here belongs to another question now.
    public func restart(_ load: @escaping Load) {
        cancel()
        self.load = load
        state = .loading
        if askedAt != nil { ask() }
    }

    /// Puts a newer value here, such as the answer to an action. One that is on its way may be older.
    public func replace(_ value: Value) {
        cancel()
        state = .shown(value)
    }

    /// Changes what is here, for example after the user changed what a row is about.
    public func change(_ edit: (Value) -> Value) {
        if case .shown(let value, let failure) = state { state = .shown(edit(value), failure: failure) }
    }

    private func cancel() {
        request?.cancel()
        request = nil
    }

    private func ask() {
        guard request == nil else { return }
        askedAt = time.now()
        if case .failed = state { state = .loading }
        let load = load
        request = Task {
            let answer: Result<Value?, APIError>
            do throws(APIError) { answer = .success(try await load()) } catch { answer = .failure(error) }
            // The answer can arrive although the request was cancelled.
            guard !Task.isCancelled else { return }
            request = nil
            switch answer {
            case .success(let value): state = value.map { .shown($0) } ?? .empty
            case .failure(let error): fail(error)
            }
        }
    }

    private func fail(_ error: APIError) {
        // Nobody should see what the installation no longer has.
        let isGone = error == .notFound || error == .rejected(reason: "starrocks_required")
        state = value.flatMap { isGone ? nil : .shown($0, failure: error) } ?? .failed(error)
    }
}

/// How long to wait before the next request that the user did not ask for.
public func refreshPause(after failure: APIError?) -> Duration {
    guard case .serverUnavailable(let pause?)? = failure else { return .seconds(60) }
    return .seconds(max(pause, 60))
}

/// Calls `check` every second until the calling task is cancelled. For use while a screen is visible.
@MainActor public func everySecond(_ time: ScreenTime, _ check: () -> Void) async {
    while !Task.isCancelled {
        check()
        do { try await time.sleep(.seconds(1)) } catch { return }
    }
}
