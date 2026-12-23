import Foundation

/// In which state something was, over days that end now.
public struct UptimeStrip: Equatable, Sendable {
    public enum State: Equatable, Sendable { case online, offline, unknown }

    public struct Span: Equatable, Sendable {
        public let state: State
        public let from: Date
        public let to: Date

        public init(state: State, from: Date, to: Date) {
            self.state = state
            self.from = from
            self.to = to
        }

        public var length: TimeInterval { to.timeIntervalSince(from) }
    }

    /// They touch each other, from the oldest to the newest.
    public let spans: [Span]
    public let window: TimeWindow

    public init(_ spans: [Span]) {
        self.spans = spans
        window = TimeWindow(start: spans.first?.from ?? .distantPast, now: spans.last?.to ?? .distantPast)
    }

    /// What has its length beside it when there is room: the longest first. Unknown time is wide enough to be seen
    /// without one.
    public var named: [Span] {
        spans.filter { $0.state == .offline }.sorted { ($0.length, $0.from) > ($1.length, $1.from) }
    }

    public func sentence(time: (Date) -> String) -> String {
        func words(_ span: Span) -> String {
            let word = span.state == .offline ? "Offline" : "Unknown"
            return "\(word) for \(durationText(span.length)) from \(time(span.from))."
        }
        let others = spans.filter { $0.state != .online }
        if others.isEmpty { return "Online all the time." }
        let shown = others.suffix(Self.mostSaid).map(words)
        let rest = others.count - shown.count
        return (shown + (rest > 0 ? ["And \(rest) times before."] : [])).joined(separator: " ")
    }

    private static let mostSaid = 6
}
