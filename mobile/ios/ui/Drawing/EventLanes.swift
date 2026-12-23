import Foundation

public enum Trouble: Equatable, Sendable {
    case critical, warning
}

/// What stands beside an entry of the event list.
public enum EventMark: Equatable, Sendable {
    /// Still open: a coloured bar runs from the entry up to now.
    case open(Trouble)
    /// Over, after so many seconds: a short grey mark.
    case over(TimeInterval)
    /// Something that a person or the app did: a dot.
    case action
}

/// The bars left of the event list, whose newest entry is the first. The oldest bar is on the left.
public struct EventLanes: Equatable, Sendable {
    /// Room for more would leave none for the words. The entries without a bar have a short mark in their colour.
    public static let most = 6

    /// The bar of each entry, counted from the left. Nil for an entry without one.
    public let lanes: [Int?]
    public let count: Int

    public init(_ marks: [EventMark]) {
        let open = marks.indices.filter { if case .open = marks[$0] { true } else { false } }
        // The critical ones first, and the newest of the others.
        let critical = open.filter { marks[$0] == .open(.critical) }
        let kept = Set((critical + open.filter { !critical.contains($0) }).prefix(Self.most))
        var lanes: [Int?] = Array(repeating: nil, count: marks.count)
        for (lane, index) in kept.sorted(by: >).enumerated() { lanes[index] = lane }
        self.lanes = lanes
        count = kept.count
    }

    /// The bars that pass the entry on their way up to now. The one of the entry itself starts there.
    public func passing(_ index: Int) -> [Int] { lanes[(index + 1)...].compactMap { $0 } }

    /// The length of the grey mark of something that is over.
    public static func length(of seconds: TimeInterval) -> Double { min(30, max(6, seconds / 240)) }
}
